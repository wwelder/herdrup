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
            LiveActivityController.shared.setPendingCards(
                pendingCount, newest: entries.first { $0.isPending() }?.id)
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
    /// Cards whose answer is on its way.
    @Published private(set) var sending: Set<String> = []
    /// What a card's `on-reply` script printed, until its own `outcome` says more.
    @Published private(set) var outputs: [String: String] = [:]
    @Published var confirming: Choice?
    /// A card to open in the reader, from a tapped question push.
    @Published var opening: String?
    /// The card whose answer was just sent, and the next one that waits for the owner (nil
    /// when none does): the reader showing the answered card moves on.
    struct Answered: Equatable {
        let id: String
        let next: String?
    }
    @Published var answered: Answered?
    /// Why an answer did not go out, under the alert's title.
    struct Failure: Equatable {
        var title = "Couldn't send"
        let message: String
    }
    @Published var failure: Failure?
    /// The asking of a card (its generation, by the card's id) that herdr refused an answer to
    /// because the card had been asked again: the owner has been told of that change, so the
    /// card's open page does not say it a second time when the new question arrives.
    private(set) var refused: [String: String] = [:]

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
            let served = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return FeedCards.newestFirst(starred.map { served[$0.id] ?? $0 })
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

    /// The card named `id`. A question push, and a mark from before cards had a machine, name
    /// it `source/id`: that finds the card of that name on whichever machine serves it.
    func entry(id: String) -> FeedEntry? {
        if let entry = entries.first(where: { $0.id == id }) { return entry }
        let named = legacyMatches(id)
        if !named.isEmpty { return named.count == 1 ? named[0] : nil }
        // Served nowhere now: the copy its star keeps.
        return starred.first { $0.id == id }
    }

    /// The cards a push or Live Activity names by `source/id`, which carries no machine. Two
    /// machines can serve the same id (each its own approvals, its own daily), and opening the
    /// first would let the owner answer the wrong machine's card, so `entry(id:)` opens one
    /// only when exactly one machine has it. A question that has been answered counts as the
    /// answer its herdr keeps for it (`FeedCards.named`), so an open page and the question's
    /// own push go on to that answer.
    func legacyMatches(_ id: String) -> [FeedEntry] {
        FeedCards.named(id, in: entries)
    }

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
    func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        let saved = SavedHostsStore.shared.hosts
        let picked = UserDefaults.standard.string(forKey: FeedPreference.machineKey) ?? ""
        let hosts = saved.contains { $0.id.uuidString == picked } ? saved.filter { $0.id.uuidString == picked } : saved
        let known = Set(hosts.map(\.id.uuidString))
        machines = machines.filter { known.contains($0.key) }
        // A listing that an answer or a read mark overtook is dropped (`generation`), and the
        // reader sends a mark right after an answer, as it moves on to the next card. Read
        // again then, so an answer the machine keeps as a card of its own ("Waiting for the
        // asker") shows now and not at the next minute's reading.
        // ponytail: three readings at most; after that the next minute's.
        var readings = 0
        var listed: Int
        repeat {
            listed = generation
            readings += 1
            await withTaskGroup(of: Void.self) { group in
                for host in hosts {
                    group.addTask { await self.load(host) }
                }
            }
        } while listed != generation && readings < 3
        merge()
        if hosts.isEmpty { badge() }
        saveCache()
    }

    private func load(_ host: SavedHost) async {
        let machine = host.id.uuidString
        // A machine saved without its secret on this phone has no feed to read here.
        guard FleetClients.shared.client(for: host) != nil else { return }
        let started = generation
        let asked = Date()
        do {
            guard let files = try await FleetClients.shared.feedList(for: host) else {
                machines[machine] = Served(problem: .unsupported)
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
            for card in cards where card.outcome != nil { outputs[card.id] = nil }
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
            if let now = entries.first(where: { $0.legacyID == star.id }) {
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
        let entry = choice.entry
        guard !sending.contains(entry.id) else { return }
        // Whichever session serves the feed takes the answer, an agent's question included:
        // herdr hands the answer to the asking pane's own session itself.
        guard let client = FleetClients.shared.feedClient(forMachine: entry.machine) else {
            failure = Failure(message: "The machine this card came from is no longer saved on this phone.")
            return
        }
        sending.insert(entry.id)
        defer { sending.remove(entry.id) }
        do {
            // The generation of the card as it was shown and tapped, not as it is now: herdr
            // refuses the answer when the card has been asked again since.
            let output = try await client.feedAct(source: entry.source, id: entry.cardID,
                                                  generation: entry.question?.generation,
                                                  action: choice.action?.id, text: choice.text)
            generation += 1
            // The answer went to the asking that was shown. While it was on its way (herdr
            // runs the source's on-reply before it returns) a listing may have brought the
            // same id asked again. That question still waits for the owner: nothing of this
            // answer is written onto it, and its page stays open.
            let asked: (FeedEntry) -> Bool = { $0.id == entry.id && $0.question?.generation == entry.question?.generation }
            guard !entries.contains(where: { $0.id == entry.id && !asked($0) }) else {
                await load()
                return
            }
            let next = FeedCards.next(after: entry.id, in: pending)?.id
            let reply = FeedReply(action: choice.action?.id, text: choice.text, at: Date())
            if let index = entries.firstIndex(where: asked) {
                entries[index].reply = reply
            }
            // Into what the machine served too, which `merge` rebuilds from and the cache
            // keeps: a refresh that fails or loses the race must not reopen the question.
            if let machine = entry.machine,
               let index = machines[machine]?.entries.firstIndex(where: asked) {
                machines[machine]?.entries[index].reply = reply
                machines[machine]?.readAt = Date()
                saveCache()
            }
            badge()
            outputs[entry.id] = output
            setRead([entry], true)
            answered = Answered(id: entry.id, next: next)
        } catch let error as APIError {
            // The machine refused, so what is listed here is behind it, and so is a listing
            // already on its way: that one is dropped and read again (`load`).
            generation += 1
            switch (error.code, entry.state) {
            case ("feed_card_changed", _):
                // Nothing was saved; the listing below brings the question it asks now, to the
                // timeline and to the card's page alike (the id is the same).
                refused[entry.id] = entry.question?.generation
                failure = Failure(title: "The question changed",
                                  message: "This card was asked again after it was shown here, so your answer was not sent. Answer the question it asks now.")
            case ("feed_already_answered", .some):
                failure = Failure(title: "Already answered",
                                  message: "This card has an answer already, from another device or a moment ago. Yours was not sent.")
            default:
                // The reader offers a written reply on every card. A herdr from before that
                // takes text only on a card that asked for it, and says so in these words.
                failure = Failure(message: error.message == "the card takes no text"
                    ? "The herdr on the feed machine is too old to take a written reply to this card. Update herdr there, or clear the reply and pick one of the card's choices."
                    : error.message)
            }
        } catch {
            failure = Failure(message: error.localizedDescription)
        }
        await load()
    }

    /// An answered card is read, on every device, whatever was marked.
    func isRead(_ entry: FeedEntry) -> Bool { entry.reply != nil || readIDs.contains(entry.id) }
    func isStarred(_ entry: FeedEntry) -> Bool { starred.contains { $0.id == entry.id } }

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
            starred.removeAll { $0.id == entry.id }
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
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                header
                content
            }
            .background(Palette.ground)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: String.self) { id in
                // Keyed by the card: a push that opens a card while another is being read
                // replaces the path's one element, and without the key the reader on screen
                // keeps its state, and so the card it had.
                // ponytail: keyed by the path's element, which the reader's own paging does
                // not change. Opened on A and paged to B, a push for A leaves B on screen;
                // move the paging into the path if that ever matters.
                FeedReaderView(entryID: id).id(id)
            }
        }
        .onChange(of: store.opening, initial: true) { _, card in
            guard let card else { return }
            store.opening = nil
            // A push names the card `source/id`; the timeline names it by its machine too.
            // "" (a Live Activity tap that names no card) closes any open reader, so the
            // unanswered cards on top of the timeline show rather than an old card.
            path = card.isEmpty ? [] : [store.entry(id: card)?.id ?? card]
            if card.isEmpty, !store.filter.isTimeline { store.filter = .all }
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
                    ForEach(pending) { entry in
                        FeedAskCard(entry: entry, sending: store.sending.contains(entry.id),
                                    onOpen: { path.append(entry.id) },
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
                    ForEach(waiting) { entry in row(entry) }
                } header: {
                    sectionHeader("Waiting for the asker", tint: Palette.textDim)
                        .accessibilityIdentifier("feed-waiting")
                }
            }
            // Answered cards are in the order of the answers, so under the day of the answer.
            ForEach(days(entries, by: store.filter == .answered ? { $0.reply?.at } : { $0.date }), id: \.day) { day in
                Section {
                    ForEach(day.entries) { entry in row(entry) }
                } header: {
                    sectionHeader(day.day, tint: Palette.textFaint)
                }
            }
            if entries.isEmpty {
                Text(store.filter == .starred ? "Star an item to keep it here."
                     : store.filter == .answered ? "A card you answer stays here for 30 days."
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
        return Button { path.append(entry.id) } label: {
            FeedRow(entry: entry, read: read, starred: starred, output: store.outputs[entry.id])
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
                 [[answer, output ?? entry.wake?.output].compactMap { $0 }.joined(separator: " — "),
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

/// One card, full screen: its markdown body, and for a question the answer bar (text field
/// and buttons) at the bottom. Star and up/down to the neighbouring cards are in the bottom
/// bar. Opening it marks it read. Once its answer is sent it shows the next card that waits
/// for the owner, or goes back to the timeline when none does.
struct FeedReaderView: View {
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var entryID: String
    @State private var text = ""
    @FocusState private var typing: Bool
    /// The reading size the owner set for Chat applies to a card too.
    @AppStorage(ChatTextSize.storageKey) private var fontSize = ChatTextSize.defaultPoints
    /// The agent whose page is open over the card, to ask about it.
    @State private var asking: FeedAskTarget?

    init(entryID: String) {
        _entryID = State(initialValue: entryID)
    }

    var body: some View {
        let entry = store.entry(id: entryID)
        // A question pages through the other questions, an answer its asker has yet to confirm
        // through the others like it; anything else through the timeline.
        let list = [store.pending, store.waiting].first { $0.contains { $0.id == entry?.id } } ?? store.visible
        let index = list.firstIndex { $0.id == entry?.id }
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
                    if entry.isPending() { answerBar(entry) }
                }
                .environment(\.chatTextScale, CGFloat(fontSize / ChatTextSize.defaultPoints))
            } else if store.legacyMatches(entryID).count > 1 {
                Text("More than one machine has a card by this name. Open it from the timeline.")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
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
        .onAppear { if let entry { store.setRead([entry], true) } }
        // The open question was asked again under the same id. What the owner read, and any
        // reply they are writing, was for the earlier asking, and an answer from here now goes
        // to the new one: say so first. The reply stays in the field.
        .onChange(of: entry.map { [$0.id, $0.question?.generation] }) { old, new in
            guard let old, let new, old[0] == new[0], let was = old[1], let now = new[1], was != now,
                  let entry, entry.isPending() else { return }
            // Already said, when herdr refused an answer to the earlier asking.
            guard store.refused[entry.id] != was else { return }
            store.failure = .init(
                title: "The question changed",
                message: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "This card was asked again while it was open. Read it again before you answer."
                    : "This card was asked again while you were writing. Read it again: your reply is still in the field.")
        }
        .onChange(of: store.answered) { _, answered in
            guard let answered, answered.id == entry?.id else { return }
            store.answered = nil
            if let next = answered.next.flatMap({ store.entry(id: $0) }) {
                show(next)
            } else {
                dismiss()
            }
        }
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
            FeedStatusLine(entry: entry, output: store.outputs[entry.id], lines: nil)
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
        let sending = store.sending.contains(entry.id)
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
        entryID = next.id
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
