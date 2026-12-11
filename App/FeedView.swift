import HerdrKit
import SwiftUI
import UserNotifications

/// Which saved machine holds the feed. Agents on every machine push their cards to that one
/// machine, and the Feed tab reads it whichever machine is open in Agents.
enum FeedPreference {
    /// `SavedHost.id.uuidString`; "" (or a machine no longer saved) reads every saved machine.
    static let machineKey = "feed.machine"
}

/// The feed's state, shared by the tab and the iPad sidebar: what the feed's machine serves
/// (`FeedPreference`; every saved machine merged into one timeline until one is picked), and
/// the owner's read and starred marks. Read marks are the machine's (`feed.mark`), so a card
/// dealt with on one device is dealt with on all of them; this device's copy is what shows
/// until the machine answers, and all there is for a herdr that keeps none. Stars stay on the
/// device. The feed does not follow the machine open in Agents, and an answer goes back to the
/// machine that serves the card. A singleton like `PushCenter`, so it outlives the home view's
/// per-session remount.
@MainActor
final class FeedStore: ObservableObject {
    static let shared = FeedStore()

    enum Filter: Hashable {
        case all, starred, answered, feed(String)

        /// All or one source: the cards as they came, with "Needs you" above them. Starred and
        /// Answered are collections the owner made.
        var isTimeline: Bool { self != .starred && self != .answered }
    }

    /// One source folder, on any machine.
    struct Source: Identifiable, Hashable {
        let id: String
        var title: String { id }
    }

    enum Problem: Equatable { case unsupported, failed(String) }

    /// An answer waiting on the card's `confirm` question.
    struct Choice: Identifiable {
        let entry: FeedEntry
        let action: FeedAction?
        let text: String?
        var id: String { entry.id }
    }

    @Published private(set) var entries: [FeedEntry] = [] {
        // The Live Activity's island shows this count; the lock screen calls it Unhandled.
        // The home-screen widget shows it too.
        didSet {
            // A tap on the activity opens the newest card that waits, where that is an older
            // herdr's: its link carries a card id and no asking. For a card of a herdr with
            // states the tap opens the Feed, where the card is as its machine lists it.
            // ponytail: carry the asking in the activity's state to open that card's page.
            let newest = entries.first { $0.isPending() }
            LiveActivityController.shared.setPendingCards(
                pendingCount, newest: newest?.state == nil ? newest?.id : nil)
            WidgetSync.update(pendingCards: pendingCount, byMachine: pendingByMachine)
        }
    }
    @Published private(set) var sources: [Source] = []
    /// Cards the machine could not serve or that are not cards, as "source/id: why".
    @Published private(set) var unreadable: [String] = []
    @Published private(set) var problem: Problem?
    @Published private(set) var loaded = false
    @Published private(set) var loading = false
    @Published var filter: Filter = .all { didSet { settle() } }
    /// On (the default), what the owner has read or answered stays in the timeline, drawn as
    /// read. Off, the timeline holds what is unread, plus what was read since it last settled,
    /// so a row doesn't vanish under the finger or out of the reader's paging.
    @Published var showRead = UserDefaults.standard.object(forKey: "feed.showRead") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showRead, forKey: "feed.showRead")
            settle()
        }
    }
    @Published private(set) var readIDs: Set<String>
    @Published private(set) var readSinceSettled: Set<String> = []
    @Published private(set) var starred: [FeedEntry]
    // What the owner does to a question is kept by its asking (`FeedAsking`), not by the
    // card's id: a source with receipts asks again under the same id, and an answer gets an
    // id of its own. For a card without receipts the two name the same thing.
    /// The askings that take no answer for now: one is on its way, or was sent or refused on
    /// a herdr with states and its machine has not listed its feed since (`unsettled`).
    @Published private(set) var sending: Set<FeedAsking> = []
    /// What a card's `on-reply` script printed, by asking, until its herdr's own record of
    /// the wake or the card's `outcome` says more.
    @Published private(set) var outputs: [FeedAsking: String] = [:]
    @Published var confirming: Choice?
    /// What a tapped notification or Live Activity opens: the card by the name its herdr
    /// gives it (`source/id`; "" is the timeline itself) and, from a herdr with receipts,
    /// the asking the notification spoke of.
    struct Opening: Equatable {
        let card: String
        var generation: String? = nil
        /// `card` is a card's id from the app's own link, not a notification's `source/id`.
        var byID = false
    }
    @Published var opening: Opening?
    /// A tapped link, on its way to a page: what it carried, the readings of the feed begun
    /// by the tap, and which tap it was (two taps are two pages, whatever they carried).
    struct Link: Hashable {
        let card: String
        let generation: String?
        let byID: Bool
        let since: Int
        let tap: Int
    }
    private var taps = 0
    /// Readings of the feed begun so far, and the last of them to have ended.
    private(set) var readingsBegun = 0
    @Published private(set) var readingsEnded = 0
    /// The reading each machine's listing is from. Not kept across launches, unlike the
    /// listing: what the cache holds is from no reading of this run.
    private var listedIn: [String: Int] = [:]
    /// A reading was asked for while one was on its way: one more is begun after it.
    private var again = false
    /// An answer sent or refused on a herdr with states. What it left behind is whatever
    /// the machine lists next: until then the asking takes no other answer (`sending`).
    private struct Unsettled {
        let asking: FeedAsking
        /// The card's id as it was answered: still listed under it, with that asking, it was
        /// answered the old way (a reply file) and takes a read mark like any card.
        let id: String
        let since: Int
        let answered: Bool
    }
    private var unsettled: [String: [Unsettled]] = [:]
    /// The asking whose answer was just sent, and the next card that waits for the owner
    /// (nil when none does): the reader showing that asking moves on.
    struct Answered: Equatable {
        let asking: FeedAsking
        let next: FeedAsking?
    }
    @Published var answered: Answered?
    /// Why an answer did not go out, under the alert's title.
    struct Failure: Equatable {
        var title = "Couldn't send"
        let message: String
    }
    @Published var failure: Failure?
    // ponytail: the newest 3000 read marks; older ones fall off and would show unread again.
    private static let readCap = 3000
    private var readOrder: [String]
    /// Read marks changed here that their machine has yet to confirm, by card: kept across
    /// launches, and sent again at every load until it has them.
    private var unsent: [String: Bool]
    /// The machines this device's own read marks have gone up to (`FeedMarks.settle`).
    private var met: Set<String>
    /// The machines whose cards have taken over the read marks from before the feed had
    /// several machines (`FeedMarks.legacy`): once each, so such a mark cannot come back
    /// over a card the owner has since marked unread, here or on another device.
    private var adopted: Set<String>
    private var sendingMarks = false
    private var marksChanged = false
    /// What one machine served last. A machine that cannot be reached keeps its cards on
    /// screen and says why in `unreadable`.
    private struct Served {
        var entries: [FeedEntry] = []
        var sources: Set<String> = []
        var unreadable: [String] = []
        /// Nil once the machine has served its feed; before that, why it has not.
        var problem: Problem?
        var served = false
        /// When the request that served `entries` started, or when an answer given here
        /// last changed them: how old this machine's count of waiting cards is.
        var readAt = Date.distantPast
    }
    private var machines: [String: Served] = [:]
    /// Bumped by an answer, so a list fetched before it can't put the card back as unanswered.
    private var generation = 0

    private init() {
        let defaults = UserDefaults.standard
        readOrder = defaults.stringArray(forKey: "feed.read") ?? []
        readIDs = Set(readOrder)
        unsent = defaults.dictionary(forKey: "feed.read.unsent") as? [String: Bool] ?? [:]
        met = Set(defaults.stringArray(forKey: "feed.read.met") ?? [])
        adopted = Set(defaults.stringArray(forKey: "feed.read.adopted") ?? [])
        starred = defaults.data(forKey: "feed.starred")
            .flatMap { try? JSONDecoder().decode([FeedEntry].self, from: $0) } ?? []
        // Last launch's cards, so the Feed is full the moment the app opens; `load` refreshes.
        if let data = try? Data(contentsOf: Self.cacheURL),
           let cached = try? JSONDecoder().decode([String: Cached].self, from: data) {
            machines = cached.mapValues { Served(entries: $0.entries, sources: Set($0.sources), served: true) }
            merge()
        }
    }

    /// What each machine served last, kept on the phone between launches.
    private struct Cached: Codable {
        var entries: [FeedEntry]
        var sources: [String]
    }
    private static let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("feed-cache.json")

    // ponytail: rewrites the whole cache after every load (about once a minute).
    private func saveCache() {
        let cached = machines.filter { $0.value.served }
            .mapValues { Cached(entries: $0.entries, sources: $0.sources.sorted()) }
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: Self.cacheURL, options: .atomic)
    }

    /// The cards that wait for the owner, newest first: "Needs you", above the timeline.
    var pending: [FeedEntry] {
        filter.isTimeline ? picked.filter { $0.isPending() } : []
    }

    /// The answers whose asker has yet to report that it is done (or reported that it could
    /// not): "Waiting for the asker", between "Needs you" and the timeline. They show whatever
    /// the read mark and the card's expiry, until the asker's receipt says done; the failed
    /// and the overdue ones first.
    var waiting: [FeedEntry] {
        filter.isTimeline ? FeedCards.waitingForAsker(picked) : []
    }

    /// The Feed tab's badge: every card waiting for the owner, whatever the filter.
    var pendingCount: Int { entries.filter { $0.isPending() }.count }

    /// The app icon's badge (the Dock's on the Mac) is the same count. Set when the feed has
    /// just said something new (a machine answered, an answer was sent, no machine is left),
    /// not at every merge: the cards kept from last launch or from before a refresh that
    /// failed are older than the number a push may have set since.
    // ponytail: a reading that started before a push and lands after it puts the older count
    // back until the next reading (a minute) or push.
    private func badge() {
        UNUserNotificationCenter.current().setBadgeCount(pendingCount)
    }

    /// The same count for each machine that served its feed, by `SessionChoice.machineKey`:
    /// the widget's own refresh asks one machine, and replaces only that machine's part.
    private var pendingByMachine: [String: (count: Int, readAt: Date)] {
        var counts: [String: (count: Int, readAt: Date)] = [:]
        for host in SavedHostsStore.shared.hosts {
            guard let served = machines[host.id.uuidString], served.served,
                  let endpoint = HostEndpoint.parse(host.host) else { continue }
            let key = SessionChoice.machineKey(username: host.username, host: endpoint.host, port: endpoint.port)
            let waiting = served.entries.filter { $0.isPending() }.count
            // Two saved entries for one machine: as old as the older reading.
            counts[key] = (waiting + (counts[key]?.count ?? 0), min(served.readAt, counts[key]?.readAt ?? served.readAt))
        }
        return counts
    }

    /// The timeline the filter picks, newest first, without the cards that wait for the owner.
    /// Starred items are kept whole on the phone, so they outlive the feed dropping them;
    /// while still served, the served copy shows.
    var visible: [FeedEntry] {
        switch filter {
        case .all, .feed:
            return showRead ? settled : settled.filter { !isRead($0) || readSinceSettled.contains($0.id) }
        case .answered:
            return FeedCards.answered(entries)
        case .starred:
            // A star is on an asking: the same id asked again is not the starred question.
            let served = Dictionary(entries.map { ($0.asking, $0) }, uniquingKeysWith: { a, _ in a })
            return FeedCards.newestFirst(starred.map { served[$0.asking] ?? $0 })
        }
    }

    /// How many read items the unread timeline leaves out.
    var hiddenReadCount: Int {
        guard !showRead, filter.isTimeline else { return 0 }
        return settled.count - visible.count
    }

    /// The filter's cards that wait for nobody: neither the owner nor their asker.
    private var settled: [FeedEntry] {
        picked.filter { !$0.isPending() && !$0.isWaitingForAsker }
    }

    /// The served entries the filter picks.
    private var picked: [FeedEntry] {
        if case .feed(let source) = filter { return entries.filter { $0.source == source } }
        return entries
    }

    /// Drops what was read from the unread timeline.
    func settle() { readSinceSettled = [] }

    var title: String {
        switch filter {
        case .all: return "Feed"
        case .starred: return "Starred"
        case .answered: return "Answered"
        case .feed(let source): return source
        }
    }

    /// The card of one asking as its machine lists it now: the question while it waits, the
    /// answer kept for it after. Nil when it is not listed.
    func entry(_ asking: FeedAsking) -> FeedEntry? {
        entries.first { $0.asking == asking }
    }

    /// The machines whose feed is read: the one picked, or every saved one that this phone
    /// holds the secret of.
    private var scope: [SavedHost] {
        let saved = SavedHostsStore.shared.hosts
        let picked = UserDefaults.standard.string(forKey: FeedPreference.machineKey) ?? ""
        return saved.contains { $0.id.uuidString == picked } ? saved.filter { $0.id.uuidString == picked } : saved
    }

    /// A link was tapped: what its page goes by, and a reading of the feed begun from now on.
    func link(_ opening: Opening) -> Link {
        taps += 1
        let link = Link(card: opening.card, generation: opening.generation, byID: opening.byID,
                        since: readingsBegun, tap: taps)
        Task { await load(fresh: true) }
        return link
    }

    /// What `link` opens, by what the machines list now (`FeedCards.match`).
    func match(_ link: Link) -> FeedLinkMatch {
        FeedCards.match(link.card, generation: link.generation, byID: link.byID, in: entries)
    }

    /// Whether a reading begun after `link` was tapped has ended.
    func hasRead(since link: Link) -> Bool { readingsEnded > link.since }

    /// Whether the card's machine has listed its feed in this run. What the phone kept from
    /// an earlier run is not what the machine lists now, and does not say what its herdr is.
    func hasListed(_ entry: FeedEntry) -> Bool { entry.machine.map { listedIn[$0] != nil } ?? true }

    /// The saved machine's name, for a card's source line. Nil while one machine serves the
    /// whole feed, where the name would say nothing.
    func machineLabel(_ entry: FeedEntry) -> String? {
        guard machines.values.filter({ $0.served }).count > 1, let id = entry.machine else { return nil }
        return SavedHostsStore.shared.hosts.first { $0.id.uuidString == id }?.label
    }

    /// Reads the feed's machine, or every saved machine at once when none is picked. Each
    /// machine's cards land as it answers, so a machine that is asleep delays only itself.
    // ponytail: with no machine picked, every saved machine is dialled on every load, a minute
    // apart, reachable or not (a dead one costs its 15 s connect budget).
    ///
    /// `fresh`: what is listed is known to be behind (an answer went out or was refused, a
    /// notification was tapped), so a reading begun from now on is wanted, also when one is
    /// on its way already.
    func load(fresh: Bool = false) async {
        if fresh { again = true }
        guard !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        let hosts = scope
        let known = Set(hosts.map(\.id.uuidString))
        machines = machines.filter { known.contains($0.key) }
        // A machine that is no longer read has listed nothing in this run, as far as an
        // answer goes (`send`). What waits for its listing (`unsettled`) keeps waiting.
        listedIn = listedIn.filter { known.contains($0.key) }
        // A listing that an answer or a read mark overtook is dropped (`generation`), and a
        // reading may have been asked for while this one was on its way (`again`). Read
        // again then, so an answer the machine keeps as a card of its own ("Waiting for the
        // asker") shows now and not at the next minute's reading.
        // ponytail: three readings at most for a read mark, after that the next minute's.
        // A machine that does not answer the reading after an answer is asked again at the
        // next one; the askings that wait for it (`unsettled`) take no answer meanwhile.
        var tries = 0
        var listed: Int
        repeat {
            listed = generation
            again = false
            tries += 1
            readingsBegun += 1
            let mine = readingsBegun
            await withTaskGroup(of: Void.self) { group in
                for host in hosts {
                    group.addTask { await self.load(host) }
                }
            }
            readingsEnded = mine
        } while again || (listed != generation && tries < 3)
        merge()
        if hosts.isEmpty { badge() }
        saveCache()
    }

    private func load(_ host: SavedHost) async {
        let machine = host.id.uuidString
        // A machine saved without its secret on this phone has no feed to read here.
        guard FleetClients.shared.client(for: host) != nil else { return }
        let started = generation
        let reading = readingsBegun
        let asked = Date()
        do {
            guard let files = try await FleetClients.shared.feedList(for: host) else {
                machines[machine] = Served(problem: .unsupported)
                settle(machine, reading: reading, cards: [])
                merge()
                badge()
                return
            }
            guard generation == started else { return }
            var cards: [FeedEntry] = []
            var broken: [String] = []
            for file in files {
                do {
                    cards.append(try FeedCards.entry(file, machine: machine))
                } catch {
                    broken.append("\(host.label): \(file.source)/\(file.id): \(file.error ?? "not a JSON card")")
                }
            }
            machines[machine] = Served(entries: cards, sources: Set(files.map(\.source)), unreadable: broken, served: true,
                                       readAt: asked)
            for card in cards where card.outcome != nil { outputs[card.asking] = nil }
            settle(machine, reading: reading, cards: cards)
            // Before the machine's marks are settled, so what an old mark carries over is
            // sent up with the rest the first time.
            adoptLegacyReadMarks(machine, cards)
            settleMarks(machine, cards)
        } catch {
            var kept = machines[machine] ?? Served()
            let transport = error as? TransportError
            if transport?.machineHasNoHerdr == true, kept.entries.isEmpty {
                // No herdr to ask there (none installed, or no session running): a machine
                // without a feed, which is not a problem. It is one only while cards it
                // served before are on screen, since those may be out of date.
                kept.problem = nil
                kept.unreadable = []
                // It answered: it has no feed.
                settle(machine, reading: reading, cards: [])
            } else {
                let why = transport?.description ?? error.localizedDescription
                kept.problem = .failed(why)
                kept.unreadable = ["\(host.label): couldn't be reached (\(why))"]
            }
            machines[machine] = kept
            merge()
            return
        }
        merge()
        badge()
    }

    /// `machine` listed its feed (`cards`) in `reading`. The answers sent to it before that
    /// reading began are settled: each asking takes answers again if it is still listed as
    /// waiting, and is whatever the listing says otherwise.
    private func settle(_ machine: String, reading: Int, cards: [FeedEntry]) {
        listedIn[machine] = reading
        guard let waiting = unsettled[machine] else { return }
        let left = waiting.filter { $0.since >= reading }
        unsettled[machine] = left.isEmpty ? nil : left
        for answer in waiting where answer.since < reading {
            sending.remove(answer.asking)
            // Answered the old way, the card is listed as before, under its id: read, like
            // any card the owner answered. A kept answer is listed read by its herdr, and
            // an id that is another asking by now is not this answer's to mark.
            if answer.answered, let card = cards.first(where: { $0.asking == answer.asking }), card.id == answer.id {
                setRead([card], true)
            }
        }
    }

    /// Read marks made when the feed came from one machine name a card `source/id`. They
    /// carry over to the card of that name on `machine`, the first time it serves its feed.
    private func adoptLegacyReadMarks(_ machine: String, _ cards: [FeedEntry]) {
        guard !adopted.contains(machine) else { return }
        let carried = FeedMarks.legacy(read: readIDs, cards: cards)
        readIDs.formUnion(carried)
        readOrder.append(contentsOf: carried)
        adopted.insert(machine)
        UserDefaults.standard.set(readOrder, forKey: "feed.read")
        UserDefaults.standard.set(adopted.sorted(), forKey: "feed.read.adopted")
    }

    /// Takes a machine's read marks as it just served them, and sends it the ones it lacks.
    private func settleMarks(_ machine: String, _ cards: [FeedEntry]) {
        guard cards.contains(where: { $0.read != nil }) else { return }
        let settled = FeedMarks.settle(read: readIDs, unsent: unsent, cards: cards, firstMeeting: !met.contains(machine))
        let dropped = readIDs.subtracting(settled.read)
        readOrder.removeAll { dropped.contains($0) }
        readOrder.append(contentsOf: settled.read.subtracting(readIDs).sorted())
        readIDs = settled.read
        // This machine's cards only: a mark for a card it no longer serves has nowhere to go.
        unsent = unsent.filter { !$0.key.hasPrefix(machine + "|") }.merging(settled.unsent) { _, new in new }
        met.insert(machine)
        saveMarks()
        UserDefaults.standard.set(met.sorted(), forKey: "feed.read.met")
        Task { await sendMarks() }
    }

    private func saveMarks() {
        if readOrder.count > Self.readCap {
            let dropped = readOrder.prefix(readOrder.count - Self.readCap)
            readIDs.subtract(dropped)
            readOrder.removeFirst(dropped.count)
        }
        UserDefaults.standard.set(readOrder, forKey: "feed.read")
        UserDefaults.standard.set(unsent, forKey: "feed.read.unsent")
    }

    /// Tells each machine the read marks it has yet to confirm, one request for the cards read
    /// and one for those unread. What fails stays in `unsent` for the next load.
    private func sendMarks() async {
        guard !sendingMarks else {
            marksChanged = true
            return
        }
        sendingMarks = true
        defer { sendingMarks = false }
        repeat {
            marksChanged = false
            let served = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let marks = unsent.compactMap { id, read in served[id].map { (card: $0, read: read) } }
                .filter { $0.card.read != nil }
            for (machine, marks) in Dictionary(grouping: marks, by: { $0.card.machine ?? "" }) {
                guard let client = FleetClients.shared.feedClient(forMachine: machine) else { continue }
                for read in [true, false] {
                    let cards = marks.filter { $0.read == read }.map(\.card)
                    guard !cards.isEmpty,
                          (try? await client.feedMark(cards.map { (source: $0.source, id: $0.cardID) }, read: read)) != nil
                    else { continue }
                    // A list fetched before the machine had the marks must not undo them.
                    generation += 1
                    for card in cards where unsent[card.id] == read { unsent[card.id] = nil }
                }
            }
            saveMarks()
        } while marksChanged
    }

    /// One timeline out of what the machines served.
    private func merge() {
        let all = machines.values
        entries = FeedCards.newestFirst(all.flatMap(\.entries))
        sources = Set(all.flatMap(\.sources)).sorted().map { Source(id: $0) }
        unreadable = all.flatMap(\.unreadable).sorted()
        // The feed as a whole has a problem only when no machine served one: an old herdr on
        // every machine, or none reachable.
        if all.contains(where: { $0.served }) || all.isEmpty {
            problem = nil
        } else if all.allSatisfy({ $0.problem == .unsupported }) {
            problem = .unsupported
        } else {
            problem = all.compactMap { served -> Problem? in
                if case .failed = served.problem { return served.problem }
                return nil
            }.first
        }
        if !all.isEmpty { loaded = true }
        // A confirmation is for the card as it read when it was asked.
        if let asked = confirming?.entry, entry(asked.asking)?.shown != asked.shown { confirming = nil }
        adoptLegacyStars()
        let stars = FeedCards.stars(starred, servedAs: entries)
        if stars != starred {
            starred = stars
            UserDefaults.standard.set(try? JSONEncoder().encode(starred), forKey: "feed.starred")
        }
        if case .feed(let source) = filter, loaded, !sources.contains(where: { $0.id == source }) { filter = .all }
    }

    /// A star made when the feed came from one machine names a card `source/id`. It carries
    /// over to the card of that name on whichever machine serves it.
    private func adoptLegacyStars() {
        var restarred = false
        for (index, star) in starred.enumerated() where star.machine == nil {
            // Not a card with receipts: which asking of it was starred cannot be told, so
            // that star keeps its copy (`FeedCards.stars`).
            if let now = entries.first(where: { $0.legacyID == star.id && $0.question == nil }) {
                starred[index] = now
                restarred = true
            }
        }
        if restarred { UserDefaults.standard.set(try? JSONEncoder().encode(starred), forKey: "feed.starred") }
    }

    /// The owner picked `action` (or sent `text`) on `entry`: asks the card's `confirm`
    /// question first, if it has one.
    func choose(_ entry: FeedEntry, _ action: FeedAction?, text: String?) {
        let choice = Choice(entry: entry, action: action, text: text)
        if entry.confirm != nil {
            confirming = choice
        } else {
            Task { await send(choice) }
        }
    }

    /// Sends the answer to the machine that serves the card.
    func send(_ choice: Choice) async {
        let shown = choice.entry
        let asking = shown.asking
        guard !sending.contains(asking) else { return }
        // Whichever session serves the feed takes the answer, an agent's question included:
        // herdr hands the answer to the asking pane's own session itself.
        guard let client = FleetClients.shared.feedClient(forMachine: shown.machine) else {
            failure = Failure(message: "The machine this card came from is no longer saved on this phone.")
            return
        }
        // What the phone kept from an earlier run is not what the machine lists now, and may
        // be from before its herdr had states or generations. Before the first answer to a
        // machine in a run its feed is read (again when a read mark overtook the listing).
        if let machine = shown.machine, listedIn[machine] == nil,
           let host = scope.first(where: { $0.id.uuidString == machine }) {
            sending.insert(asking)
            for _ in 0..<3 where listedIn[machine] == nil { await load(host) }
            sending.remove(asking)
        }
        // The answer goes to the card as it was shown and tapped, and only while its machine
        // lists, in this run, that same asking under the same id, reading the same (title,
        // body, choices), and from a herdr with states as waiting. A copy that only a star or
        // the cache keeps, and a card that changed while a confirmation was open or since
        // the tap, get nothing.
        guard let entry = self.entry(asking), entry.id == shown.id, entry.shown == shown.shown,
              shown.machine.map({ listedIn[$0] != nil }) ?? true,
              entry.state == nil ? shown.state == nil : entry.isPending() else {
            failure = Failure(title: "Not sent",
                              message: "This card is no longer in the feed as it was shown, so nothing was sent.")
            return
        }
        guard entry.state != nil, let machine = entry.machine else {
            await sendAsBefore(Choice(entry: entry, action: choice.action, text: choice.text), to: client)
            return
        }
        sending.insert(asking)
        var answered = false
        do {
            // herdr checks the generation against the card it has now, and refuses the answer
            // when the card has been asked again since.
            outputs[asking] = try await client.feedAnswer(source: entry.source, id: entry.cardID,
                                                         generation: entry.question?.generation,
                                                         action: choice.action?.id, text: choice.text)
            answered = true
        } catch let error as APIError {
            switch error.code {
            case "feed_card_changed":
                failure = Failure(title: "The question changed",
                                  message: "This card was asked again after it was shown here, so your answer was not sent. Open it again from the Feed to answer the question it asks now.")
            case "feed_already_answered":
                failure = Failure(title: "Already answered",
                                  message: "This card has an answer already, from another device or a moment ago. Yours was not sent.")
            default:
                failure = Failure(message: error.message)
            }
        } catch {
            // No word from the machine: the answer may have been saved all the same.
            failure = Failure(message: error.localizedDescription)
        }
        // Nothing is written onto the card here. What the answer left behind (a kept answer
        // waiting for its asker, a reply file, another question under the id, nothing) is
        // what the machine lists next, and until it has listed, the asking takes no other
        // answer. A listing already on its way is from before, and is dropped.
        generation += 1
        unsettled[machine, default: []].append(Unsettled(asking: asking, id: entry.id, since: readingsBegun, answered: answered))
        if answered {
            let waiting = pending.filter { $0.asking == asking || !sending.contains($0.asking) }
            self.answered = Answered(asking: asking, next: FeedCards.next(after: entry.id, in: waiting)?.asking)
        }
        await load(fresh: true)
    }

    /// The answer to a card of a herdr without states, as it has always been sent: the card
    /// is written on at once as answered and read, and the feed is read again.
    private func sendAsBefore(_ choice: Choice, to client: HerdrClient) async {
        let entry = choice.entry
        let asking = entry.asking
        sending.insert(asking)
        defer { sending.remove(asking) }
        do {
            let output = try await client.feedAct(source: entry.source, id: entry.cardID,
                                                  action: choice.action?.id, text: choice.text)
            generation += 1
            let next = FeedCards.next(after: entry.id, in: pending)?.asking
            let reply = FeedReply(action: choice.action?.id, text: choice.text, at: Date())
            // Onto the asking that was answered, byte for byte, if it is still listed.
            if let index = entries.firstIndex(where: { $0.asking == asking && $0.state == nil }) {
                entries[index].reply = reply
            }
            // Into what the machine served too, which `merge` rebuilds from and the cache
            // keeps: a refresh that fails or loses the race must not reopen the question.
            if let machine = entry.machine,
               let index = machines[machine]?.entries.firstIndex(where: { $0.asking == asking && $0.state == nil }) {
                machines[machine]?.entries[index].reply = reply
                machines[machine]?.readAt = Date()
                saveCache()
            }
            badge()
            outputs[asking] = output
            setRead([entry], true)
            answered = Answered(asking: asking, next: next)
        } catch let error as APIError {
            // The reader offers a written reply on every card. A herdr from before that
            // takes text only on a card that asked for it, and says so in these words.
            failure = Failure(message: error.message == "the card takes no text"
                ? "The herdr on the feed machine is too old to take a written reply to this card. Update herdr there, or clear the reply and pick one of the card's choices."
                : error.message)
        } catch {
            failure = Failure(message: error.localizedDescription)
        }
        await load()
    }

    /// An answered card is read, on every device, whatever was marked.
    func isRead(_ entry: FeedEntry) -> Bool { entry.reply != nil || readIDs.contains(entry.id) }
    func isStarred(_ entry: FeedEntry) -> Bool { starred.contains { $0.asking == entry.asking } }

    func setRead(_ entries: [FeedEntry], _ read: Bool) {
        for entry in entries {
            if read, !readIDs.contains(entry.id) {
                readIDs.insert(entry.id)
                readOrder.append(entry.id)
                readSinceSettled.insert(entry.id)
            } else if !read, readIDs.remove(entry.id) != nil {
                readOrder.removeAll { $0 == entry.id }
            } else {
                continue
            }
            // The machine keeps the mark, for the other devices; an answer already is one.
            if entry.read != nil, entry.reply == nil { unsent[entry.id] = read }
        }
        saveMarks()
        Task { await sendMarks() }
    }

    func toggleStar(_ entry: FeedEntry) {
        if isStarred(entry) {
            starred.removeAll { $0.asking == entry.asking }
        } else {
            starred.append(entry)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(starred), forKey: "feed.starred")
    }
}

/// The Feed tab, in the manner of Reeder: the cards that wait for the owner ("Needs you",
/// with their buttons inline) above one timeline of everything else, newest first and grouped
/// by day. A dot marks what is unread; swipe right to toggle read, left to star. The title is
/// the timeline picker (all, starred, one source).
struct FeedView: View {
    @ObservedObject private var store = FeedStore.shared
    @State private var path: [FeedPage] = []

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                header
                content
            }
            .background(Palette.ground)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: FeedPage.self) { page in
                // Keyed by the page: a notification tapped while another card is being read,
                // or tapped again, replaces the path's one element with a page of its own,
                // and without the key the reader on screen keeps its state, and so the card
                // it had.
                FeedReaderView(page: page).id(page)
            }
        }
        .onChange(of: store.opening, initial: true) { _, opening in
            guard let opening else { return }
            store.opening = nil
            if opening.card.isEmpty {
                // A Live Activity tap that names no card closes any open reader, so the
                // unanswered cards on top of the timeline show rather than an old card.
                path = []
                if !store.filter.isTimeline { store.filter = .all }
            } else {
                // The page is opened by what the notification carries, not by whichever card
                // the phone holds under that name now: it finds its card itself, by what the
                // machines list from now on (`FeedReaderView`).
                path = [FeedPage(link: store.link(opening))]
                return
            }
            Task { await store.load() }
        }
        .modifier(FeedAnswerPrompts(shown: path.isEmpty))
        .task { await store.load() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await store.load() }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center) {
            Menu {
                Picker("Timeline", selection: $store.filter) {
                    Label("All", systemImage: "tray.full").tag(FeedStore.Filter.all)
                    Label("Starred", systemImage: "star").tag(FeedStore.Filter.starred)
                    Label("Answered", systemImage: "arrowshape.turn.up.left").tag(FeedStore.Filter.answered)
                    ForEach(store.sources) { source in
                        Text(verbatim: source.title).tag(FeedStore.Filter.feed(source.id))
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: store.title)
                        .font(Typography.app(28, .bold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Palette.textDim)
                }
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("feed-timeline")
            Spacer(minLength: 8)
            let unread = store.visible.filter { !store.isRead($0) }
            Button {
                store.setRead(unread, true)
                store.settle()
            } label: {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(unread.isEmpty ? Palette.textFaint : Palette.text)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .gramGlass(Capsule())
            .disabled(unread.isEmpty)
            .accessibilityLabel("Mark all as read")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    // MARK: - Timeline

    @ViewBuilder
    private var content: some View {
        if let problem = store.problem, store.entries.isEmpty || problem == .unsupported {
            switch problem {
            case .unsupported:
                notice("Update herdr to read feeds",
                       "The herdr on your machines predates feed cards. Update it from Settings, then come back.")
            case .failed(let message):
                notice("Couldn't load the feed", message)
            }
        } else if !store.loaded {
            Spacer(); ProgressView().tint(Palette.textDim); Spacer()
        } else if store.sources.isEmpty {
            emptyFeeds
        } else {
            timeline
        }
    }

    private var timeline: some View {
        let pending = store.pending
        let waiting = store.waiting
        let entries = store.visible
        return List {
            if !pending.isEmpty {
                Section {
                    ForEach(pending, id: \.asking) { entry in
                        FeedAskCard(entry: entry, sending: store.sending.contains(entry.asking),
                                    onOpen: { path.append(FeedPage(asking: entry.asking)) },
                                    onChoose: { store.choose(entry, $0, text: nil) })
                            .listRowBackground(Palette.ground)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    }
                } header: {
                    sectionHeader("Needs you", tint: Palette.waiting)
                }
            }
            if !waiting.isEmpty {
                Section {
                    ForEach(waiting, id: \.asking) { entry in row(entry) }
                } header: {
                    sectionHeader("Waiting for the asker", tint: Palette.textDim)
                        .accessibilityIdentifier("feed-waiting")
                }
            }
            // Answered cards are in the order of the answers, so under the day of the answer.
            ForEach(days(entries, by: store.filter == .answered ? { $0.reply?.at } : { $0.date }), id: \.day) { day in
                Section {
                    ForEach(day.entries, id: \.asking) { entry in row(entry) }
                } header: {
                    sectionHeader(day.day, tint: Palette.textFaint)
                }
            }
            if entries.isEmpty {
                Text(store.filter == .starred ? "Star an item to keep it here."
                     : store.filter == .answered ? "A card you answer stays here for 30 days: from your answer, or where its herdr keeps receipts, from its asker's report."
                     : store.hiddenReadCount > 0 || !pending.isEmpty || !waiting.isEmpty ? "All caught up."
                     : "Nothing here yet.")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .listRowBackground(Palette.ground)
                    .listRowSeparator(.hidden)
            }
            if store.filter.isTimeline, store.hiddenReadCount > 0 || (store.showRead && entries.contains(where: store.isRead)) {
                Button { store.showRead.toggle() } label: {
                    Text(verbatim: store.showRead ? "Hide read" : "Show \(store.hiddenReadCount) read")
                        .font(Typography.app(15, .semibold))
                        .foregroundStyle(Palette.brand)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(Palette.ground)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("feed-show-read")
            }
            ForEach(store.unreadable, id: \.self) { problem in
                Label {
                    Text(verbatim: problem)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(Typography.app(13))
                .foregroundStyle(Palette.textFaint)
                .listRowBackground(Palette.ground)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .modifier(NoTopScrollEdgeEffect())
        .refreshable { store.settle(); await store.load() }
    }

    /// Fills its row with the ground, so a pinned header covers the rows passing under it
    /// (the system's own backdrop for it is off: `NoTopScrollEdgeEffect`).
    private func sectionHeader(_ title: String, tint: Color) -> some View {
        Text(verbatim: title)
            .font(Typography.app(13, .semibold))
            .foregroundStyle(tint)
            .textCase(nil)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.ground)
            .listRowInsets(EdgeInsets())
    }

    private func row(_ entry: FeedEntry) -> some View {
        let read = store.isRead(entry)
        let starred = store.isStarred(entry)
        return Button { path.append(FeedPage(asking: entry.asking)) } label: {
            FeedRow(entry: entry, read: read, starred: starred, output: store.outputs[entry.asking])
        }
        .buttonStyle(.plain)
        .listRowBackground(Palette.ground)
        .listRowSeparatorTint(Palette.hairlineQuiet)
        .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 16))
        .swipeActions(edge: .leading) {
            // An answered card stays read.
            if entry.reply == nil {
                Button { store.setRead([entry], !read) } label: {
                    Label(read ? "Unread" : "Read", systemImage: read ? "circle.fill" : "checkmark")
                }
                .tint(Palette.brand)
            }
        }
        .swipeActions(edge: .trailing) {
            Button { store.toggleStar(entry) } label: {
                Label(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star.fill")
            }
            .tint(Palette.waiting)
        }
        .contextMenu {
            if entry.reply == nil {
                Button { store.setRead([entry], !read) } label: {
                    Label(read ? "Mark as unread" : "Mark as read", systemImage: read ? "circle" : "checkmark.circle")
                }
            }
            Button { store.toggleStar(entry) } label: {
                Label(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star")
            }
            if let link = entry.link {
                ShareLink(item: link)
            }
        }
    }

    private struct Day { let day: String; let entries: [FeedEntry] }

    /// Consecutive entries under their day ("Today", "Yesterday", a weekday, a date).
    private func days(_ entries: [FeedEntry], by date: (FeedEntry) -> Date?) -> [Day] {
        var result: [Day] = []
        for entry in entries {
            let day = date(entry).map { GramDates.separator(for: $0).day } ?? "Undated"
            if result.last?.day == day {
                result[result.count - 1] = Day(day: day, entries: result[result.count - 1].entries + [entry])
            } else {
                result.append(Day(day: day, entries: [entry]))
            }
        }
        return result
    }

    private var emptyFeeds: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("No cards yet")
                    .font(Typography.app(20, .semibold))
                    .foregroundStyle(Palette.text)
                Text("Scripts on your machines publish here. Each JSON file in a folder under this one is a card: something to read, or a question with buttons. Write it to a temporary name and rename it into place, so it's never read half-written.")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                CopyableCommand(command: "~/.config/herdr/feeds/<source>/<id>.json")
            }
            .padding(20)
        }
        .refreshable { await store.load() }
    }

    private func notice(_ title: String, _ message: String) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Text(verbatim: title)
                .font(Typography.app(18, .semibold))
                .foregroundStyle(Palette.text)
            Text(verbatim: message)
                .font(Typography.app(15))
                .foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)
            Button("Try again") { Task { await store.load() } }
                .font(Typography.app(15, .semibold))
                .padding(.top, 6)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}

/// An answer's `confirm` question and its "Couldn't send" alert. The timeline shows them
/// while no card is open, and an open card's page shows its own: in the split layout (iPad,
/// Mac) what the timeline presents does not appear while a page covers it, so from an open
/// card a failed answer said nothing and a card with a `confirm` question could not be answered.
private struct FeedAnswerPrompts: ViewModifier {
    @ObservedObject private var store = FeedStore.shared
    /// False on the timeline while a card's page is open, so one view presents at a time.
    let shown: Bool

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                store.confirming?.entry.confirm ?? "",
                isPresented: Binding(get: { shown && store.confirming != nil }, set: { if !$0 { store.confirming = nil } }),
                titleVisibility: .visible,
                presenting: store.confirming
            ) { choice in
                Button(choice.action?.label ?? "Send", role: choice.action?.isDestructive == true ? .destructive : nil) {
                    Task { await store.send(choice) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert(Text(verbatim: store.failure?.title ?? ""),
                   isPresented: Binding(get: { shown && store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: store.failure?.message ?? "")
            }
    }
}

/// Turns off the list's top scroll edge effect, which iOS 26 draws behind a pinned section
/// header. Every section header on screen joins that effect, and on a Mac it is sized to reach
/// the lowest of them, so it blurred every card above that header. The headers carry their
/// own ground instead.
private struct NoTopScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

/// A card's source and time, as the timeline and the cards set them above the title.
private struct FeedMeta: View {
    let entry: FeedEntry
    var starred = false

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: ([FeedStore.shared.machineLabel(entry), entry.source].compactMap { $0 }
                .joined(separator: " · ")).uppercased())
                .font(Typography.app(11, .semibold))
                .kerning(0.6)
                .lineLimit(1)
            if let date = entry.date {
                Text(verbatim: date.formatted(date: .omitted, time: .shortened))
                    .font(Typography.app(12))
            }
            Spacer(minLength: 0)
            if let expires = entry.expires, entry.isPending() {
                Text(verbatim: "Until " + feedTime(expires))
                    .font(Typography.app(12))
                    .foregroundStyle(Palette.waiting)
            }
            if starred {
                Image(systemName: "star.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.waiting)
            }
        }
        .foregroundStyle(Palette.textFaint)
    }
}

/// A time today, or the day and the time.
private func feedTime(_ date: Date) -> String {
    Calendar.current.isDateInToday(date)
        ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
}

/// How long ago, in a few letters: "12 min. ago".
private func feedAgo(_ date: Date) -> String {
    // A machine's clock a little ahead of the phone's must not read "in 5 sec.".
    min(date, Date()).formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
}

/// The preview line under a card's title: its summary, or its body as plain text.
private func feedPreview(_ entry: FeedEntry) -> String {
    (entry.summary ?? ChatMessageText.plain(entry.body))
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
}

/// A card waiting for the owner, in "Needs you": its buttons sit on the card. Reply is always
/// one of them and opens the card with the text field, so the owner can answer in their own
/// words when none of the card's choices is the one they want.
private struct FeedAskCard: View {
    let entry: FeedEntry
    let sending: Bool
    let onOpen: () -> Void
    let onChoose: (FeedAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FeedMeta(entry: entry)
            Text(verbatim: entry.title)
                .font(Typography.app(17, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(3)
            let preview = feedPreview(entry)
            if !preview.isEmpty, preview != entry.title {
                Text(verbatim: preview)
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(3)
            }
            FeedActionButtons(entry: entry, sending: sending, onChoose: onChoose, onReply: onOpen)
                .padding(.top, 6)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.hairlineQuiet))
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityIdentifier("feed-ask-\(entry.id)")
    }
}

/// A card's actions as pills: the first is filled with ink (the design's acting control), the
/// rest quiet, a destructive one in red. Reply, where the caller offers it, comes last.
private struct FeedActionButtons: View {
    let entry: FeedEntry
    let sending: Bool
    let onChoose: (FeedAction) -> Void
    var onReply: (() -> Void)?
    /// Opens the agent to ask about the card (the reader, when there is one to ask).
    var onAsk: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(entry.actions.enumerated()), id: \.element.id) { index, action in
                pill(action.label, primary: index == 0 && !action.isDestructive,
                     destructive: action.isDestructive) { onChoose(action) }
            }
            if let onReply {
                pill("Reply", primary: entry.actions.isEmpty, destructive: false, action: onReply)
            }
            Spacer(minLength: 0)
            if sending { ProgressView().controlSize(.small).tint(Palette.textDim) }
            if let onAsk {
                Button(action: onAsk) {
                    Label("Ask agent", systemImage: "bubble.left.and.text.bubble.right")
                        .font(Typography.app(15, .semibold))
                        .lineLimit(1)
                        .foregroundStyle(Palette.brand)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .contentShape(Capsule())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("feed-ask-agent")
            }
        }
        .disabled(sending)
    }

    private func pill(_ label: String, primary: Bool, destructive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(Typography.app(15, .semibold))
                .lineLimit(1)
                .foregroundStyle(primary ? Palette.ground : destructive ? Palette.died : Palette.text)
                .padding(.horizontal, 16)
                .frame(minHeight: 36)
                .background(Capsule().fill(primary ? Palette.text : Palette.surfaceRaised))
                .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
    }
}

/// Under a settled card's preview: the owner's answer and what came of it, or that it expired.
/// For an answer its herdr keeps until the asker confirms: whether the asker has said what it
/// did with it, and what it said.
private struct FeedStatusLine: View {
    let entry: FeedEntry
    let output: String?
    /// Nil on the card's own page, where the asker's words are shown whole.
    var lines: Int? = 3

    var body: some View {
        // Still with the asker: how long ago the answer went stands on the line below.
        let unconfirmed = entry.state == .answeredWaiting || entry.state == .overdue
        let answered = entry.reply?.at.map(feedAgo).map { " · answered " + $0 } ?? ""
        // The answer, what came of it, and when the owner gave it: also under a card whose
        // publisher has since written its outcome.
        // What the machine says is wrong with the card: why it has no buttons.
        if let problem = entry.problem {
            line("exclamationmark.triangle.fill", problem, Palette.died)
        }
        if let answer = entry.replySummary {
            // What the source's program printed as it took the answer: from this answer's
            // own request, or as the machine keeps it with the answer.
            line("arrowshape.turn.up.left.fill",
                 [[answer, entry.wake == nil ? output : entry.wake?.output].compactMap { $0 }.joined(separator: " — "),
                  unconfirmed ? nil : entry.reply?.at.map(feedTime)]
                    .compactMap { $0 }.joined(separator: " · "),
                 Palette.textDim)
        }
        switch entry.state {
        case .answeredWaiting:
            line("hourglass", "Waiting for the asker" + answered, Palette.textDim)
        case .overdue:
            line("exclamationmark.circle.fill", "No confirmation for 15+ min" + answered, Palette.waiting)
        case .failed:
            line("xmark.octagon.fill", receipt("Not done"), Palette.died)
        case .done:
            line("checkmark.circle.fill", receipt("Done"), Palette.done)
        default:
            EmptyView()
        }
        // Waking the source's program with the answer has not worked so far. It is a note:
        // the asker may still fetch the answer itself.
        if entry.isWaitingForAsker, let note = entry.wake?.note {
            line("bell.slash", note, Palette.textFaint)
        }
        if let outcome = entry.outcome {
            line("checkmark.circle.fill", outcome, Palette.done)
        } else if entry.state == .expired || (entry.replySummary == nil && entry.asks && entry.isExpired()) {
            line("clock", "Expired", Palette.textFaint)
        }
    }

    /// "Not done (league-judge, 1:48 PM): <what the asker reported>".
    private func receipt(_ lead: String) -> String {
        guard let receipt = entry.receipt else { return lead }
        let who = [receipt.by, receipt.date.map(feedTime)].compactMap { $0 }.filter { !$0.isEmpty }
        return lead + (who.isEmpty ? "" : " (" + who.joined(separator: ", ") + ")") + ": " + receipt.text
    }

    private func line(_ icon: String, _ text: String, _ tint: Color) -> some View {
        Label {
            Text(verbatim: text).lineLimit(lines)
        } icon: {
            Image(systemName: icon).font(.system(size: 12))
        }
        .font(Typography.app(14, .medium))
        .foregroundStyle(tint)
    }
}

/// A timeline row: the source and time over the title, the first lines of the card, and
/// what came of a question.
private struct FeedRow: View {
    let entry: FeedEntry
    let read: Bool
    let starred: Bool
    let output: String?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(read ? Color.clear : Palette.brand)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                FeedMeta(entry: entry, starred: starred)
                // An answer still with its asker is read, and not yet behind the owner.
                let dim = read && !entry.isWaitingForAsker
                Text(verbatim: entry.title)
                    .font(Typography.app(17, .semibold))
                    .foregroundStyle(dim ? Palette.textDim : Palette.text)
                    .lineLimit(3)
                let preview = feedPreview(entry)
                if !preview.isEmpty, preview != entry.title {
                    Text(verbatim: preview)
                        .font(Typography.app(15))
                        .foregroundStyle(dim ? Palette.textFaint : Palette.textDim)
                        .lineLimit(3)
                }
                FeedStatusLine(entry: entry, output: output)
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(read ? "" : "Unread")
    }
}

/// One page of the reader, as the Feed's navigation path holds it.
struct FeedPage: Hashable {
    /// From a row: the asking the row showed. The page is that asking's, not whichever card
    /// has its id when the page appears.
    var asking: FeedAsking?
    /// From a notification or a Live Activity: what it named.
    var link: FeedStore.Link?
}

/// One card, full screen: its markdown body, and for a question the answer bar (text field
/// and buttons) at the bottom. Star and up/down to the neighbouring cards are in the bottom
/// bar. Opening it marks it read. Once its answer is sent it shows the next card that waits
/// for the owner, or goes back to the timeline when none does.
///
/// A page is one asking's (`FeedAsking`) and never becomes another's by itself: it goes on
/// to the answer kept for its asking, and when that asking leaves the feed (the card was
/// asked again, or withdrawn) it keeps what it showed, takes no answer and points to the
/// Feed. Only the owner moves it, with the bottom bar's arrows.
///
/// A page opened by a link (a notification, the Live Activity) is an asking's, and takes an
/// answer, only where `FeedCards.match` says the link means exactly that card: an older
/// herdr's, as ever. On a herdr with states a link's page is to read, and points to the Feed.
struct FeedReaderView: View {
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    /// The asking this page is of. Nil while a link's card is not found for certain.
    @State private var pinned: FeedAsking?
    /// The notification that opened the page, until its card is found.
    @State private var link: FeedStore.Link?
    /// The card as its machine last listed it, for when it leaves the feed.
    @State private var last: FeedEntry?
    /// The reply being written to `pinned`. The answer bar shows for no other asking.
    @State private var text = ""
    @FocusState private var typing: Bool
    /// The reading size the owner set for Chat applies to a card too.
    @AppStorage(ChatTextSize.storageKey) private var fontSize = ChatTextSize.defaultPoints
    /// The agent whose page is open over the card, to ask about it.
    @State private var asking: FeedAskTarget?

    init(page: FeedPage) {
        _pinned = State(initialValue: page.asking)
        _link = State(initialValue: page.link)
    }

    /// Why the page takes no answer, and whether it points to the Feed. Without a text the
    /// page says nothing: there is nothing on it to answer.
    private struct Doubt: Equatable {
        var text = ""
        var checking = false
        var toFeed = true
    }

    /// What the page shows: the card, and when it must take no answer, why.
    private var shown: (entry: FeedEntry?, doubt: Doubt?) {
        if let pinned {
            if let entry = store.entry(pinned) { return (entry, nil) }
            // No longer listed: the copy a star keeps, or from a herdr with states the card
            // as it was last listed (an older herdr's card is gone from the page, as ever).
            return unlisted(store.starred.first { $0.asking == pinned } ?? last.flatMap { $0.state == nil ? nil : $0 })
        }
        guard let link else { return (nil, nil) }
        switch store.match(link) {
        case .exact(let entry):
            // From the phone's copy the page is the card's at once, as ever, once its machine
            // has listed its feed in this run.
            if store.hasListed(entry) { return (entry, nil) }
            return store.hasRead(since: link)
                ? (entry, Doubt(text: "This card's machine could not be read, so the card may be out of date and takes no answer here. Open the Feed to see what waits."))
                : (entry, Doubt(text: "Checking this card with its machine…", checking: true))
        case .inexact(nil, .gone) where link.generation == nil:
            // Served nowhere now: the copy its star keeps.
            return unlisted(store.starred.first { $0.id == link.card })
        case .inexact(nil, .several) where link.generation == nil:
            return (nil, Doubt(text: "More than one machine has a card by this name. Open it from the timeline.", toFeed: false))
        case .inexact(_, .gone) where !store.hasRead(since: link):
            return (nil, Doubt(text: "Checking which card this notification is about…", checking: true))
        case .inexact(let entry, let doubt):
            // Nothing to answer on it: just the card.
            if let entry, !entry.isPending(), doubt != .gone { return (entry, Doubt()) }
            switch doubt {
            case .origin:
                return (entry, Doubt(text: "A notification does not say which machine it is from, so this page takes no answer. Open the Feed to answer."))
            case .gone:
                return (entry, Doubt(text: "The question this notification was about is not in the feed now: it was asked again or withdrawn, or its machine could not be read. Open the Feed to see what waits."))
            case .several:
                return (entry, Doubt(text: "More than one machine has this card. Open the Feed to answer the one you mean."))
            case .unnamed:
                return (entry, Doubt(text: "This link cannot tell this card from another of its name, so this page takes no answer. Open the Feed to answer."))
            }
        }
    }

    /// A card no machine lists now: to read. A question among them takes no answer, since
    /// what its id asks by now, if anything, is not what is shown.
    private func unlisted(_ copy: FeedEntry?) -> (entry: FeedEntry?, doubt: Doubt?) {
        guard let copy, copy.isPending() else { return (copy, nil) }
        return (copy, Doubt(text: "This card is no longer in the feed as it is shown here: it was asked again, or withdrawn. Open the Feed to see what waits."))
    }

    /// Back to the timeline, where every card that waits is listed as its machine has it.
    private var toFeed: some View {
        Button("Open the Feed") { store.opening = .init(card: "") }
            .font(Typography.app(15).weight(.semibold))
            .foregroundStyle(Palette.brand)
    }

    var body: some View {
        let (entry, doubt) = shown
        // A question pages through the other questions, an answer its asker has yet to confirm
        // through the others like it; anything else through the timeline.
        let list = [store.pending, store.waiting].first { $0.contains { $0.id == entry?.id } } ?? store.visible
        // A link's page is not a place in the Feed's lists: it does not page on to cards
        // that take answers.
        let index = pinned == nil ? nil : list.firstIndex { $0.id == entry?.id }
        Group {
            if let entry {
                ScrollView {
                    article(entry)
                }
                .scrollDismissesKeyboard(.interactively)
                .id(entry.id)
                // On a wide window the card takes the width the owner chose for Chat and Gram
                // (one width for all three), and its edges drag the same way.
                .conversationColumnResizer(.feed)
                .safeAreaInset(edge: .bottom) {
                    if let doubt {
                        if !doubt.text.isEmpty { doubtBar(doubt) }
                    } else if entry.asking == pinned, entry.isPending() {
                        answerBar(entry)
                    }
                }
                .environment(\.chatTextScale, CGFloat(fontSize / ChatTextSize.defaultPoints))
            } else if let doubt, !doubt.text.isEmpty {
                VStack(spacing: 14) {
                    if doubt.checking { ProgressView() }
                    Text(doubt.text)
                        .font(Typography.app(15))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                    if doubt.toFeed { toFeed }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.loading {
                // A new card's push opens it before the phone has fetched it.
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("This card is no longer in the feed.")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.ground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                if let entry {
                    Button { store.toggleStar(entry) } label: {
                        Image(systemName: store.isStarred(entry) ? "star.fill" : "star")
                    }
                    .accessibilityLabel(store.isStarred(entry) ? "Unstar" : "Star")
                }
                Spacer()
                Button { move(list, index, -1) } label: { Image(systemName: "chevron.up") }
                    .disabled(index.map { $0 == 0 } ?? true)
                    .accessibilityLabel("Previous")
                Button { move(list, index, 1) } label: { Image(systemName: "chevron.down") }
                    .disabled(index.map { $0 == list.count - 1 } ?? true)
                    .accessibilityLabel("Next")
                Spacer()
                if let link = entry?.link {
                    ShareLink(item: link)
                }
            }
        }
        .modifier(FeedAnswerPrompts(shown: true))
        // On the page, not on the Feed's stack: in the split layout what is attached to the
        // stack does not present while a card is pushed.
        .fullScreenCover(item: $asking) { FeedAgentPage(target: $0) }
        .onAppear { if let entry, doubt == nil { store.setRead([entry], true) } }
        // A link's page becomes its asking's once its card is found for certain.
        .onChange(of: pinned == nil && doubt == nil ? entry?.asking : nil, initial: true) { _, found in
            guard let found else { return }
            pinned = found
            link = nil
            if let entry { store.setRead([entry], true) }
        }
        .onChange(of: pinned.flatMap { store.entry($0) }, initial: true) { _, listed in
            if let listed { last = listed }
        }
        // A reply is for the card as it read while it was written: a card that reads
        // otherwise now (one without a generation, rewritten under its id) starts empty.
        .onChange(of: entry?.shown) { _, _ in text = "" }
        .onChange(of: store.answered) { _, answered in
            guard let answered, answered.asking == pinned else { return }
            store.answered = nil
            if let next = answered.next.flatMap({ store.entry($0) }) {
                show(next)
            } else {
                dismiss()
            }
        }
    }

    /// In the answer bar's place on a page that takes no answer: why, and the way to the Feed.
    private func doubtBar(_ doubt: Doubt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                if doubt.checking { ProgressView().controlSize(.small) }
                Text(doubt.text)
                    .font(Typography.app(14))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if doubt.toFeed { toFeed }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Palette.ground)
    }

    private func article(_ entry: FeedEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            FeedMeta(entry: entry)
            Group {
                if let link = entry.link {
                    Link(destination: link) { Text(verbatim: entry.title) }
                } else {
                    Text(verbatim: entry.title)
                }
            }
            .font(Self.titleFont(entry.title))
            .foregroundStyle(Palette.text)
            .padding(.top, 6)
            if let date = entry.date {
                Text(verbatim: date.formatted(date: .long, time: .shortened))
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .padding(.top, 4)
            }
            if !entry.body.isEmpty {
                ChatMarkdownView(markdown: entry.body, tone: .article)
                    .padding(.top, 18)
            }
            FeedStatusLine(entry: entry, output: store.outputs[entry.asking], lines: nil)
                .padding(.top, 18)
        }
        .textSelection(.enabled)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 32)
        .conversationColumn(cap: Self.compactWidth, probe: "feed-column")
    }

    /// The most a card takes on a phone. On a wide window the shared conversation column
    /// decides (`conversationColumn`).
    private static let compactWidth: CGFloat = 680

    /// A headline is set large. A title that is a whole question, as a fleet card's is, would
    /// fill the screen in that size, so it steps down with its length and reads as a lead.
    static func titleFont(_ title: String) -> Font {
        switch title.count {
        case ...60: return Typography.app(26, .bold)
        case ...120: return Typography.app(22, .bold)
        default: return Typography.app(19, .semibold)
        }
    }

    /// The text field over the card's buttons. Send answers with the text alone, whatever
    /// buttons the card has: the owner is never made to pick a choice they do not want in
    /// order to say something else. A button sends the text along with it.
    private func answerBar(_ entry: FeedEntry) -> some View {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sending = store.sending.contains(entry.asking)
        let placeholder = entry.input.flatMap { $0.isEmpty ? nil : $0 } ?? "Reply"
        let ask: (() -> Void)? = FeedAskTarget(entry).map { target in
            return {
                typing = false
                asking = target
            }
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .font(Typography.app(16))
                    .foregroundStyle(Palette.text)
                    .focused($typing)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .accessibilityIdentifier("feed-reply-field")
                Button {
                    typing = false
                    store.choose(entry, nil, text: note)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Palette.ground)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(note.isEmpty ? Palette.textFaint : Palette.text))
                }
                .buttonStyle(.plain)
                .disabled(note.isEmpty || sending)
                .accessibilityLabel("Send")
            }
            // The row also shows for a card with no buttons when there is an agent to ask.
            if !entry.actions.isEmpty || ask != nil {
                FeedActionButtons(entry: entry, sending: sending, onChoose: { action in
                    typing = false
                    store.choose(entry, action, text: note.isEmpty ? nil : note)
                }, onAsk: ask)
            } else if sending {
                ProgressView().controlSize(.small).tint(Palette.textDim)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        // Under the card, in the same column.
        .conversationColumn(cap: Self.compactWidth)
        .background(Palette.ground)
        .overlay(alignment: .top) { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
    }

    private func move(_ list: [FeedEntry], _ index: Int?, _ delta: Int) {
        guard let index, list.indices.contains(index + delta) else { return }
        show(list[index + delta])
    }

    private func show(_ next: FeedEntry) {
        pinned = next.asking
        link = nil
        last = nil
        text = ""
        store.setRead([next], true)
    }
}

/// Who a question about a card goes to: the agent that asked it, or, for a card no agent asked
/// (a script's, the fleet's), the orchestrator Gram talks to.
struct FeedAskTarget: Identifiable, Equatable {
    /// `SavedHost.id.uuidString`.
    let machine: String
    /// The agent's herdr session; nil for the machine's default one.
    let session: String?
    /// The asking agent's pane. Nil for the orchestrator, which is found by `name`.
    let paneID: String?
    /// The agent's herdr name. herdr names an agent that has none by its pane id.
    let name: String
    /// What the reply starts with: names the card for an agent that did not ask it.
    let about: String

    var id: String { [machine, session ?? "", paneID ?? "", name].joined(separator: "|") }

    init?(_ entry: FeedEntry) {
        if let asker = entry.asker, let machine = entry.machine {
            self.machine = machine
            session = asker.session == "default" ? nil : asker.session
            paneID = asker.paneID
            name = asker.agent.isEmpty ? asker.paneID : asker.agent
            about = ""
        } else {
            let defaults = UserDefaults.standard
            guard let machine = defaults.string(forKey: OrchestratorPreference.machineKey), !machine.isEmpty else {
                return nil
            }
            self.machine = machine
            session = nil
            paneID = nil
            name = defaults.string(forKey: OrchestratorPreference.agentKey) ?? OrchestratorPreference.defaultAgent
            // The file's name: for a fleet card that is the run the orchestrator tracks.
            about = "About \(entry.legacyID): "
        }
    }
}

/// An agent's own chat page, opened over a card: the owner asks about the card, reads the
/// answer, and goes back to the card to decide. For Claude Code the reply starts as `/btw `,
/// its side question: it is answered without becoming part of the agent's task, so the agent
/// goes on waiting for the card's answer. Nothing is sent until the owner sends it.
private struct FeedAgentPage: View {
    let target: FeedAskTarget
    @Environment(\.dismiss) private var dismiss
    @State private var client: HerdrClient?
    @State private var found: AgentInfo?
    @State private var problem: String?

    var body: some View {
        ZStack {
            Palette.groundMachine.ignoresSafeArea()
            if let client, let found {
                TerminalPaneContent(client: client, paneID: found.paneID, title: found.displayName, agent: found,
                                    draft: (found.agent == "claude" ? ClaudeSideAnswer.command : "") + target.about,
                                    onClose: {
                                        // An answer left open would take the agent's next message.
                                        // ponytail: not closed when the app is quit on this page.
                                        if found.agent == "claude" {
                                            Task { await client.closeClaudeSideAnswer(pane: found.paneID) }
                                        }
                                        dismiss()
                                    })
            } else {
                VStack(spacing: 12) {
                    if let problem {
                        Text(verbatim: problem)
                            .font(Typography.app(15))
                            .foregroundStyle(Palette.textDim)
                            .multilineTextAlignment(.center)
                    } else {
                        ProgressView().tint(Palette.textDim)
                        Text(verbatim: "Looking for \(target.name)")
                            .font(Typography.app(15))
                            .foregroundStyle(Palette.textDim)
                    }
                    Button("Back to the card") { dismiss() }
                        .font(Typography.app(15, .semibold))
                        .padding(.top, 6)
                }
                .padding(24)
            }
        }
        .task { await look() }
    }

    private func look() async {
        guard let machine = FleetClients.shared.client(forMachine: target.machine),
              let client = target.session == nil ? machine : machine.forSession(target.session) else {
            problem = "This device has no connection to the machine \(target.name) runs on."
            return
        }
        do {
            let agents = try await client.agentList()
            let match = agents.first { agent in
                guard let pane = target.paneID else { return agent.name == target.name }
                // The pane, and still the agent that asked: another may have started in
                // it since. An agent without a name can only be told by its pane.
                return agent.paneID == pane && (target.name == pane || agent.name == target.name)
            }
            guard let agent = match else {
                problem = "\(target.name) is no longer running there."
                return
            }
            self.client = client
            // Marked as another session's, as the All view marks one: the avatar and the
            // push mute are kept by the machine and session open in Agents, under a pane id
            // that may be somebody else's there, so they are not offered on this page.
            found = agent.inSession(target.session ?? "default")
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// The iPad sidebar's timelines: All, Starred and each source. Selecting one sets the filter the
/// Feed page in the detail column reads.
struct FeedTimelineList: View {
    @ObservedObject private var store = FeedStore.shared

    var body: some View {
        VStack(spacing: 2) {
            item(.all, "All", icon: "tray.full")
            item(.starred, "Starred", icon: "star")
            item(.answered, "Answered", icon: "arrowshape.turn.up.left")
            ForEach(store.sources) { source in
                item(.feed(source.id), source.title, icon: "folder")
            }
        }
    }

    private func item(_ filter: FeedStore.Filter, _ title: String, icon: String) -> some View {
        let selected = store.filter == filter
        return Button { store.filter = filter } label: {
            Label(title, systemImage: icon)
                .font(Typography.app(15, .medium))
                .foregroundStyle(selected ? Palette.text : Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(selected ? Palette.surfaceRaised : Color.clear,
                            in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
