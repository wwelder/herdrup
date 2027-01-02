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
        /// Images the owner answers with.
        var images: [FeedAttachment] = []
        var id: String { entry.id }
    }

    /// Images that went with an answer, by `FeedAttachment.id`: off their drafts.
    @Published private(set) var deliveredImages: Set<UUID> = []

    @Published private(set) var entries: [FeedEntry] = [] {
        // The Live Activity's island shows this count; the lock screen calls it Unhandled.
        // The home-screen widget shows it too.
        didSet {
            // A tap on the activity opens the Feed, where each card that waits is listed as
            // its machine has it.
            // ponytail: `newest` stays in the activity's state, unused; drop it with the state's next change.
            LiveActivityController.shared.setPendingCards(pendingCount, newest: nil)
            WidgetSync.update(pendingCards: pendingCount, byMachine: pendingByMachine)
            contentChanged()
        }
    }
    @Published private(set) var sources: [Source] = []
    /// Cards the machine could not serve or that are not cards, as "source/id: why".
    @Published private(set) var unreadable: [String] = []
    @Published private(set) var problem: Problem?
    @Published private(set) var loaded = false
    /// A reading is on its way. Not published: a reading that changes nothing redraws nothing.
    private var loading = false
    /// When a reading last redrew the Feed for the clock alone.
    var clockDrawn = Date()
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
    /// The replies seen on this device: what is not lights a card's "新回复".
    @Published private(set) var repliesSeen: FeedRepliesSeen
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
    /// What a tapped notification opens: the card by the name its herdr gives it
    /// (`source/id`; "" is the timeline itself, the Live Activity's tap), from a herdr with
    /// receipts the asking the notification spoke of, and the install id of the herdr that
    /// sent it, when it says.
    struct Opening: Equatable {
        let card: String
        var generation: String? = nil
        var machine: String? = nil
    }
    @Published var opening: Opening?
    /// A tapped link, on its way to a page: what it carried, the readings of the feed begun
    /// by the tap, and which tap it was (two taps are two pages, whatever they carried).
    struct Link: Hashable {
        let card: String
        let generation: String?
        let machine: String?
        let since: Int
        let tap: Int
    }
    private var taps = 0
    /// Readings of the feed begun so far, and the last of them to have ended.
    private(set) var readingsBegun = 0
    /// Published only when a tapped link waits for it (`hasRead`): a reading ends every few
    /// seconds, and each publish redraws the Feed and the open card.
    private(set) var readingsEnded = 0 {
        willSet { if let lastTapped, readingsEnded <= lastTapped { objectWillChange.send() } }
    }
    /// `Link.since` of the last link tapped.
    private var lastTapped: Int?
    /// The reading each machine's listing is from. Not kept across launches, unlike the
    /// listing: what the cache holds is from no reading of this run.
    private var listedIn: [String: Int] = [:]
    /// The install id of each machine's herdr, which its notifications name, by
    /// `SavedHost.connectionKey`. Kept across launches for a tap that starts the app, and
    /// asked for once in each run: a herdr installed anew has another.
    private var installs = UserDefaults.standard.dictionary(forKey: "feed.installs") as? [String: String] ?? [:]
    private var installsAsked: Set<String> = []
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
        /// The owner's messages about its cards; nil from a herdr without `feed.discuss`.
        var messages: [FeedMessage]? = nil
        /// The owner's order of each source's cards; nil from a herdr without `feed.order`.
        var orders: [FeedOrder]? = nil
        /// The owner's requests; nil from a herdr without `feed.create`.
        var requests: [FeedRequest]? = nil
        /// When the request that served `entries` started, or when an answer given here
        /// last changed them: how old this machine's count of waiting cards is.
        var readAt = Date.distantPast
        /// The connection it was read over (`SavedHost.connectionKey`); nil for what the cache
        /// kept. A machine edited in place keeps its id, not its feed.
        var endpoint: String? = nil
    }
    private var machines: [String: Served] = [:] { didSet { contentChanged() } }

    /// The older cards the owner asked for, by machine. Not in the cache nor in any count.
    private var older: [String: FeedOlder] = [:]
    /// How often each machine's listing lost cards: those may be older ones now, so older cards
    /// read before (`FeedOlder.asOf`) are offered again.
    private var lost: [String: Int] = [:]
    /// The names (`FeedOlder.name`) of all each machine listed last, readable or not, and of all
    /// it listed since a reading of its older cards began: none of those comes back as older.
    private var listedNames: [String: Set<String>] = [:], listedMeanwhile: [String: Set<String>] = [:]
    @Published private(set) var loadingOlder = false

    /// Whether `machine` may have older cards than those read.
    private func mayHaveOlder(_ machine: String) -> Bool {
        guard machines[machine]?.served == true else { return false }
        return older[machine].map { $0.more || $0.asOf != lost[machine] ?? 0 } ?? true
    }

    /// Whether there may be older cards to ask for, at the end of the read ones while those show.
    var hasOlder: Bool {
        !searching && (filter == .answered || (filter.isTimeline && (showRead || hiddenReadCount == 0)))
            && machines.keys.contains(where: mayHaveOlder)
    }

    /// Reads the next older cards, on until the filter shows one more.
    // ponytail: a page from each machine that has more, so 50 for each of several machines; and
    // ten pages at most for one tap on a source with few cards, the next tap goes on from there.
    func loadOlder() async {
        guard !loadingOlder else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        if filter.isTimeline, !showRead { showRead = true }
        let shown = visible.count
        // Not read, and why: each stays offered, so a later tap asks again.
        var failed: [String: String] = [:], old: Set<String> = []
        for _ in 0..<10 where hasOlder && visible.count == shown {
            for machine in machines.keys where mayHaveOlder(machine) && failed[machine] == nil && !old.contains(machine) {
                do {
                    if try await !readOlder(machine) { old.insert(machine) }
                } catch {
                    if error is CancellationError || Task.isCancelled { merge(); return }
                    failed[machine] = (error as? TransportError)?.description ?? error.localizedDescription
                }
            }
            merge()
        }
        func named(_ machine: String) -> String { savedLabel(machine) ?? "This machine" }
        let predates = old.map(named).sorted().joined(separator: ", ") + ": update herdr there to read its older cards."
        if !failed.isEmpty {
            failure = Failure(title: "Couldn't load older cards",
                              message: (failed.map { "\(named($0.key)): \($0.value)" }.sorted() + (old.isEmpty ? [] : [predates])).joined(separator: "\n"))
        } else if !old.isEmpty {
            failure = Failure(title: "Update herdr to read older cards", message: predates)
        }
    }

    private struct NotReachable: LocalizedError {
        var errorDescription: String? { "can't be reached from this device now" }
    }

    /// The next page of `machine`'s older cards; when its listing lost cards since they were
    /// read, all of them again from the newest on, as far as they went and a page more. False
    /// from a herdr without older cards.
    private func readOlder(_ machine: String) async throws -> Bool {
        // What is read belongs to the connection it was asked over, from before the first request.
        guard current(machine) else { throw NotReachable() }
        let endpoint = machines[machine]?.endpoint, asOf = lost[machine] ?? 0
        var now = older[machine] ?? FeedOlder(asOf: asOf, endpoint: endpoint), depth = 0
        if now.asOf != asOf || now.endpoint != endpoint {
            (depth, now) = (now.endpoint == endpoint ? now.count : 0, FeedOlder(asOf: asOf, endpoint: endpoint))
        }
        listedMeanwhile[machine] = listedNames[machine]
        while true {
            let start = now.before
            // Edited to another host meanwhile: these are not its cards, nor is their place.
            guard current(machine), machines[machine]?.endpoint == endpoint else { return true }
            guard let page = try await olderPage(machine, before: start) else { return false }
            // Off the main thread, as a listing's cards are.
            now = await Task.detached { [now] in
                var next = now
                next.add(page, machine: machine)
                return next
            }.value
            if !now.more || now.count > depth || now.before == start { break }
        }
        guard current(machine), machines[machine]?.endpoint == endpoint else { return true }
        now.drop(listedMeanwhile[machine] ?? [])
        older[machine] = now
        return true
    }

    /// A page of `machine`'s older cards; nil from a herdr without them.
    private func olderPage(_ machine: String, before: String?) async throws -> HerdrClient.FeedListing? {
        #if DEBUG
        if let mock = FeedMock.older { return try JSONDecoder().decode(HerdrClient.FeedListing.self, from: mock(before)) }
        #endif
        guard let client = FleetClients.shared.feedClient(forMachine: machine) else { throw NotReachable() }
        return try await client.feedOlder(before: before)
    }

    /// Each machine's cards as last listed, by source and id, each by its exact bytes. A card listed again unchanged stays
    /// the value it was: not parsed again, and equal at a glance wherever the feed is compared.
    private struct ListedCard { let file: FeedCardFile, entry: FeedEntry }
    private var listedCards: [String: [String: ListedCard]] = [:]

    /// Whether what `machine` lists was read over the connection it is saved with now, so an
    /// answer or a message for one of its cards goes where the card came from.
    private func current(_ machine: String?) -> Bool {
        #if DEBUG
        if FeedMock.listing != nil { return true }
        #endif
        guard let machine, let endpoint = machines[machine]?.endpoint else { return false }
        return SavedHostsStore.shared.hosts.first { $0.id.uuidString == machine }?.connectionKey == endpoint
    }
    /// Bumped by an answer, so a list fetched before it can't put the card back as unanswered.
    private var generation = 0

    private init() {
        // ponytail: the Board's cache, from before its functions moved into the Feed (#106).
        try? FileManager.default.removeItem(at: Self.cacheURL.deletingLastPathComponent().appendingPathComponent("board-cache.json"))
        let defaults = UserDefaults.standard
        readOrder = defaults.stringArray(forKey: "feed.read") ?? []
        readIDs = Set(readOrder)
        unsent = defaults.dictionary(forKey: "feed.read.unsent") as? [String: Bool] ?? [:]
        met = Set(defaults.stringArray(forKey: "feed.read.met") ?? [])
        adopted = Set(defaults.stringArray(forKey: "feed.read.adopted") ?? [])
        repliesSeen = Self.savedRepliesSeen()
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
    private struct Cached: Codable, Equatable {
        var entries: [FeedEntry]
        var sources: [String]
    }
    private static var cacheURL: URL {
        #if DEBUG
        if FeedMock.served != nil { return FileManager.default.temporaryDirectory.appendingPathComponent("feed-mock-cache.json") }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("feed-cache.json")
    }

    /// What the cache file holds, and the write that puts it there.
    private var saved: [String: Cached]?
    private var saving: Task<Void, Never>?

    /// Off the main thread, one write after another, and only when a reading changed the cards.
    // ponytail: rewrites the whole cache for one changed card.
    private func saveCache() {
        let cached = machines.filter { $0.value.served }
            .mapValues { Cached(entries: $0.entries, sources: $0.sources.sorted()) }
        guard cached != saved else { return }
        saved = cached
        saving = Task.detached(priority: .utility) { [url = Self.cacheURL, before = saving] in
            await before?.value
            guard let data = try? JSONEncoder().encode(cached) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// The cards that wait for the owner, newest first: "Needs you", above the timeline.
    /// The question to open after answering `asking`: the next one the timeline shows (by
    /// bucket and priority), around to the first, leaving out those with an answer on its way.
    private func nextPending(after asking: FeedAsking) -> FeedAsking? {
        guard filter.isTimeline else { return nil }
        let waiting = threads.map(\.head).filter { $0.isPending() && ($0.asking == asking || !sending.contains($0.asking)) }
        let rest = waiting.filter { $0.asking != asking }
        guard !rest.isEmpty else { return nil }
        return rest[(waiting.firstIndex { $0.asking == asking } ?? 0) % rest.count].asking
    }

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
            return settled.filter(isShown).map(\.head)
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

    /// The filter's settled threads (已读与完成), newest activity first.
    private var settled: [FeedThread] {
        threads.filter { $0.bucket == .settled }
    }

    /// Whether the timeline shows a settled thread: hidden once read, unless read cards are
    /// shown, it was read just now, or a reply on it is new.
    private func isShown(_ thread: FeedThread) -> Bool {
        showRead || !isRead(thread.head) || readSinceSettled.contains(thread.head.id) || newReplies(thread) > 0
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

    private var scopeIDs: Set<String> {
        #if DEBUG
        // The fixture alone, whatever this device has saved.
        if FeedMock.listing != nil { return [FeedMock.machine] }
        #endif
        return Set(scope.map(\.id.uuidString))
    }

    /// A link was tapped: what its page goes by, and a reading of the feed begun from now on.
    func link(_ opening: Opening) -> Link {
        taps += 1
        let link = Link(card: opening.card, generation: opening.generation, machine: opening.machine,
                        since: readingsBegun, tap: taps)
        lastTapped = link.since
        Task { await load(fresh: true) }
        return link
    }

    /// What `link` opens, by what the machines list now (`FeedCards.match`).
    func match(_ link: Link) -> FeedLinkMatch {
        FeedCards.match(link.card, generation: link.generation, machine: link.machine, installs: knownInstalls, in: entries)
    }

    /// The install id of each saved machine that has told it, by the id its cards carry.
    private var knownInstalls: [String: String] {
        SavedHostsStore.shared.hosts.reduce(into: [:]) { $0[$1.id.uuidString] = installs[$1.connectionKey] }
    }

    /// The card `link`'s page is of, once that is certain: at once for an asking of the
    /// machine the link names, else when the machines have been read since the tap. Until
    /// then another machine may turn out to have a card of that name and generation (a
    /// publisher picks both), or the name may be a later card's.
    func linked(_ link: Link) -> FeedEntry? {
        guard case .card(let entry) = match(link) else { return nil }
        if hasRead(since: link) { return entry }
        guard link.generation != nil, let sender = link.machine, let machine = entry.machine,
              knownInstalls[machine] == sender else { return nil }
        return entry
    }

    /// Asks `host`'s herdr for its install id, once in each run of the app.
    private func learnInstall(_ host: SavedHost) async {
        let key = host.connectionKey
        guard !installsAsked.contains(key),
              let id = try? await FleetClients.shared.feedClient(for: host)?.agentListing().originMachineID else { return }
        installsAsked.insert(key)
        guard installs[key] != id else { return }
        installs[key] = id
        UserDefaults.standard.set(installs, forKey: "feed.installs")
    }

    /// Whether a reading begun after `link` was tapped has ended.
    func hasRead(since link: Link) -> Bool { readingsEnded > link.since }

    /// The saved machine's name, for a card's source line. Nil while one machine serves the
    /// whole feed, where the name would say nothing.
    func machineLabel(_ entry: FeedEntry) -> String? {
        guard machines.values.filter({ $0.served }).count > 1, let id = entry.machine else { return nil }
        return savedLabel(id)
    }
    private func savedLabel(_ machine: String) -> String? {
        SavedHostsStore.shared.hosts.first { $0.id.uuidString == machine }?.label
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
        defer {
            loading = false
            if !loaded { loaded = true }
        }
        let hosts = scope
        let known = scopeIDs
        machines = machines.filter { known.contains($0.key) }
        older = older.filter { known.contains($0.key) }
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
            #if DEBUG
            await readMock()
            #endif
            await withTaskGroup(of: Void.self) { group in
                for host in hosts {
                    group.addTask { await self.load(host) }
                }
            }
            readingsEnded = mine
        } while again || (listed != generation && tries < 3)
        merge()
        // Ages ("3 min ago") and a question past its deadline follow the clock, not the machines.
        if Date().timeIntervalSince(clockDrawn) >= 60 {
            clockDrawn = Date()
            objectWillChange.send()
        }
        #if DEBUG
        if FeedMock.served != nil { saveCache() }
        if FeedMock.listing != nil { return }
        #endif
        if hosts.isEmpty { badge() }
        saveCache()
    }

    #if DEBUG
    /// Drops what the mock machine listed and the search, for the next test in this process.
    func forgetMock() {
        find("")
        machines[FeedMock.machine] = nil
        listedCards[FeedMock.machine] = nil
        older[FeedMock.machine] = nil
        sentMessages = [:]
        merge()
    }

    /// The mock's machine answers a reading: with the fixture the first time, then with what it
    /// has by now. The rest of a reading is the real one, so a test sees what it publishes.
    private func readMock() async {
        guard let mock = FeedMock.listing else { return }
        if let bytes = FeedMock.served {
            // As a machine's answer arrives: decoded anew each time, off the main thread.
            guard let listing = await Task.detached(operation: { try? JSONDecoder().decode(HerdrClient.FeedListing.self, from: bytes) }).value
            else { return }
            _ = await take(listing, listing.cards ?? [], machine: FeedMock.machine, label: "Mock", endpoint: nil,
                           reading: readingsBegun, started: generation, asked: Date())
            merge()
            return
        }
        if machines[FeedMock.machine] == nil {
            let cards = (mock.cards ?? []).compactMap { try? FeedCards.entry($0, machine: FeedMock.machine) }
            machines[FeedMock.machine] = Served(entries: cards, sources: Set(cards.map(\.source)), served: true,
                                                messages: mock.messages ?? [], orders: mock.orders,
                                                requests: mock.requests)
        }
        settleMarks(FeedMock.machine, machines[FeedMock.machine]?.entries ?? [])
    }
    #endif

    private func load(_ host: SavedHost) async {
        let machine = host.id.uuidString
        // A machine saved without its secret on this phone has no feed to read here.
        guard FleetClients.shared.client(for: host) != nil else { return }
        // Edited to another host or user since its feed was read: that feed is not this one's.
        if let endpoint = machines[machine]?.endpoint, endpoint != host.connectionKey {
            machines[machine] = nil
            listedIn[machine] = nil
            older[machine] = nil
            sentMessages = sentMessages.filter { !$0.key.hasPrefix(FeedThreads.exact(machine) + "|") }
            merge()
        }
        let started = generation
        let reading = readingsBegun
        let asked = Date()
        do {
            guard let listing = try await FleetClients.shared.feedList(for: host), let files = listing.cards else {
                machines[machine] = Served(problem: .unsupported)
                older[machine] = nil
                settle(machine, reading: reading, cards: [])
                merge()
                badge()
                return
            }
            guard await take(listing, files, machine: machine, label: host.label, endpoint: host.connectionKey,
                             reading: reading, started: started, asked: asked) else { return }
        } catch {
            // Leaving the Feed cancels a reading: that says nothing about the machine.
            if error is CancellationError || Task.isCancelled { return }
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
        // After its cards are on screen, and before the reading ends (`hasRead`).
        await learnInstall(host)
    }

    /// What a machine just listed, put in place. False when an answer overtook the listing.
    private func take(_ listing: HerdrClient.FeedListing, _ files: [FeedCardFile], machine: String, label: String,
                      endpoint: String?, reading: Int, started: Int, asked: Date) async -> Bool {
        // Off the main thread: each card is JSON of its own, a few hundred a reading.
        let (cards, unread, now) = await Task.detached { [before = listedCards[machine] ?? [:]] in
            var cards: [FeedEntry] = []
            var broken: [String] = []
            var now: [String: ListedCard] = [:]
            for file in files {
                let name = FeedThreads.exact(file.source) + "/" + FeedThreads.exact(file.id)
                do {
                    let known = before[name].flatMap { $0.file == file ? $0 : nil }
                    let card = try known ?? ListedCard(file: file, entry: FeedCards.entry(file, machine: machine))
                    now[name] = card
                    cards.append(card.entry)
                } catch {
                    broken.append("\(label): \(file.source)/\(file.id): \(file.error ?? "not a JSON card")")
                }
            }
            return (cards, broken, now)
        }.value
        guard generation == started else { return false }
        listedCards[machine] = now
        var broken = unread
        if let why = listing.messagesError { broken.append("\(label): messages: \(why)") }
        if let why = listing.ordersError { broken.append("\(label): orders: \(why)") }
        if let why = listing.requestsError { broken.append("\(label): requests: \(why)") }
        // ponytail: a question that became its answer counts as lost too; that only offers the
        // older cards again.
        let names = Set(files.map(FeedOlder.name))
        if listedNames[machine]?.isSubset(of: names) == false { lost[machine, default: 0] += 1 }
        listedNames[machine] = names
        listedMeanwhile[machine]?.formUnion(names)
        older[machine]?.drop(names)
        machines[machine] = Served(entries: cards, sources: Set(files.map(\.source)), unreadable: broken, served: true,
                                   messages: listing.messages, orders: listing.orders, requests: listing.requests,
                                   readAt: asked, endpoint: endpoint)
        for card in cards where card.outcome != nil && outputs[card.asking] != nil { outputs[card.asking] = nil }
        // Only this machine's listing settles what was sent to it, card by card.
        let listedTokens = Set((listing.messages ?? []).map {
            FeedThreads.key(machine: machine, source: $0.source, id: $0.id) + "#" + FeedThreads.exact($0.message)
        })
        // Written only when something was listed: a write publishes, and redraws the Feed.
        for key in sentMessages.keys where key.hasPrefix(FeedThreads.exact(machine) + "|")
            && sentMessages[key]?.contains(where: { listedTokens.contains(key + "#" + FeedThreads.exact($0.message)) }) == true {
            sentMessages[key]?.removeAll { listedTokens.contains(key + "#" + FeedThreads.exact($0.message)) }
            if sentMessages[key]?.isEmpty == true { sentMessages[key] = nil }
        }
        settle(machine, reading: reading, cards: cards)
        // Before the machine's marks are settled, so what an old mark carries over is
        // sent up with the rest the first time.
        adoptLegacyReadMarks(machine, cards)
        settleMarks(machine, cards)
        return true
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
            // any card the owner answered. The machine gets the mark as well, as it does
            // from `sendAsBefore`: its reply file counts as read only while it is there, and
            // a handler may remove it. A kept answer is listed read by its herdr, and an id
            // that is another asking by now is not this answer's to mark.
            if answer.answered, var card = cards.first(where: { $0.asking == answer.asking }), card.id == answer.id {
                card.reply = nil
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
        // This machine's cards only: a mark for a card it no longer serves has nowhere to go.
        let unsent = unsent.filter { !$0.key.hasPrefix(machine + "|") }.merging(settled.unsent) { _, new in new }
        // Written only when they changed: a write of `readIDs` publishes.
        if settled.read != readIDs || unsent != self.unsent {
            let dropped = readIDs.subtracting(settled.read)
            readOrder.removeAll { dropped.contains($0) }
            readOrder.append(contentsOf: settled.read.subtracting(readIDs).sorted())
            if settled.read != readIDs { readIDs = settled.read }
            self.unsent = unsent
            saveMarks()
        }
        if met.insert(machine).inserted { UserDefaults.standard.set(met.sorted(), forKey: "feed.read.met") }
        if !unsent.isEmpty { Task { await sendMarks() } }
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
            let waiting = unsent
            let served = Dictionary(entries.filter { !$0.isOlder }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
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
            if unsent != waiting { saveMarks() }
        } while marksChanged
    }

    /// One timeline out of what the machines served.
    private func merge() {
        let all = machines.values
        // The owner's requests no card was published for yet show as cards of their own.
        let older = self.older.values.flatMap(\.entries)
        let requests = machines.flatMap { machine, served in
            FeedThreads.waitingRequests(served.requests ?? [], cards: served.entries + older.filter { $0.machine == machine }, machine: machine)
        }
        // Each is written only when it changed: every write publishes, and redraws the Feed
        // and an open card, which a reading every 2 s (`FeedAwaiting`) mostly does not change.
        let entries = FeedCards.newestFirst(all.flatMap(\.entries) + requests + older)
        if entries != self.entries {
            self.entries = entries
        }
        let sources = Set(all.flatMap(\.sources) + older.map(\.source)).sorted().map { Source(id: $0) }
        if sources != self.sources { self.sources = sources }
        let unreadable = Set(all.flatMap(\.unreadable) + self.older.flatMap { machine, older in
            older.unreadable.map { "\(savedLabel(machine) ?? "Older cards"): \($0)" }
        }).sorted()
        if unreadable != self.unreadable { self.unreadable = unreadable }
        // The feed as a whole has a problem only when no machine served one: an old herdr on
        // every machine, or none reachable.
        let problem: Problem?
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
        if problem != self.problem { self.problem = problem }
        if !all.isEmpty, !loaded { loaded = true }
        // A confirmation is for the card as it read when it was asked, while it waits.
        if let asked = confirming?.entry {
            let now = entry(asked.asking)
            if now?.shown != asked.shown || now?.isPending() != true { confirming = nil }
        }
        adoptLegacyStars()
        let stars = FeedCards.stars(starred, servedAs: entries.filter { !$0.isOlder })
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
    func choose(_ entry: FeedEntry, _ action: FeedAction?, text: String?, images: [FeedAttachment] = []) {
        let choice = Choice(entry: entry, action: action, text: text, images: images)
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
        // lists, in this run, that same asking under the same id, reading the same and
        // waiting (`FeedCards.takesAnswer`). A copy that only a star or the cache keeps, and
        // a card that changed or was settled while a confirmation was open or since the
        // tap, get nothing.
        guard let entry = self.entry(asking), current(entry.machine),
              FeedCards.takesAnswer(shown, listed: entry, machineListed: shown.machine.map { listedIn[$0] != nil } ?? true) else {
            failure = Failure(title: "Not sent",
                              message: "This card is no longer in the feed as it was shown, so nothing was sent.")
            return
        }
        // Whichever session serves the feed takes the answer, an agent's question included:
        // herdr hands the answer to the asking pane's own session itself. Asked for after
        // the reading above, which may have found the session that serves the feed.
        guard let client = FleetClients.shared.feedClient(forMachine: entry.machine) else {
            failure = Failure(message: "The machine this card came from is no longer saved on this phone.")
            return
        }
        // The images are staged on the machine first: one it can't take fails the answer
        // before anything is sent, never drops the image unseen.
        var images: [HerdrClient.FeedImageRef] = []
        if !choice.images.isEmpty {
            sending.insert(asking)
            do {
                images = try await upload(choice.images, to: client)
            } catch {
                sending.remove(asking)
                failure = Failure(message: Self.describe(error))
                return
            }
            sending.remove(asking)
        }
        guard entry.state != nil, let machine = entry.machine else {
            await sendAsBefore(Choice(entry: entry, action: choice.action, text: choice.text, images: choice.images),
                               uploads: images, to: client)
            return
        }
        sending.insert(asking)
        var answered = false
        do {
            // herdr checks the generation against the card it has now, and refuses the answer
            // when the card has been asked again since.
            // And to the card's revision as listed, which reads as the card shown
            // (`takesAnswer`): a rewrite since is refused too.
            let result = try await client.feedAnswer(source: entry.source, id: entry.cardID,
                                                     generation: entry.question?.generation,
                                                     revision: entry.revision,
                                                     action: choice.action?.id, text: choice.text, images: images)
            outputs[asking] = result.output
            answered = true
            await answeredWith(choice.images, sent: images, kept: result.images)
        } catch let error as APIError {
            switch error.code {
            case "feed_card_changed":
                failure = Failure(title: "The card changed",
                                  message: "This card changed after it was shown here, so your answer was not sent. Open it again from the Feed to answer it as it reads now.")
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
        // A refused answer leaves its images staged there: dropped, as a new answer stages anew.
        if !answered { for image in images { await client.feedDiscardUpload(image.uploadID) } }
        // Nothing is written onto the card here. What the answer left behind (a kept answer
        // waiting for its asker, a reply file, another question under the id, nothing) is
        // what the machine lists next, and until it has listed, the asking takes no other
        // answer. A listing already on its way is from before, and is dropped.
        generation += 1
        unsettled[machine, default: []].append(Unsettled(asking: asking, id: entry.id, since: readingsBegun, answered: answered))
        if answered {
            self.answered = Answered(asking: asking, next: nextPending(after: asking))
        }
        await load(fresh: true)
    }

    /// The answer to a card of a herdr without states, as it has always been sent: the card
    /// is written on at once as answered and read, and the feed is read again.
    private func sendAsBefore(_ choice: Choice, uploads: [HerdrClient.FeedImageRef], to client: HerdrClient) async {
        let entry = choice.entry
        let asking = entry.asking
        sending.insert(asking)
        defer { sending.remove(asking) }
        do {
            let result = try await client.feedAnswer(source: entry.source, id: entry.cardID, generation: nil,
                                                     action: choice.action?.id, text: choice.text, images: uploads)
            let output = result.output
            await answeredWith(choice.images, sent: uploads, kept: result.images)
            generation += 1
            // The card that was answered, byte for byte: still listed under its asking, by an
            // older herdr, reading as it did. A card rewritten under its id meanwhile is not
            // written on; the reading below says what it is.
            let same: (FeedEntry) -> Bool = { $0.asking == asking && $0.state == nil && $0.shown == entry.shown }
            guard let index = entries.firstIndex(where: same) else {
                await load(fresh: true)
                return
            }
            let next = nextPending(after: asking)
            let reply = FeedReply(action: choice.action?.id, text: choice.text, at: Date())
            entries[index].reply = reply
            // Into what the machine served too, which `merge` rebuilds from and the cache
            // keeps: a refresh that fails or loses the race must not reopen the question.
            if let machine = entry.machine, let index = machines[machine]?.entries.firstIndex(where: same) {
                machines[machine]?.entries[index].reply = reply
                machines[machine]?.readAt = Date()
                saveCache()
            }
            badge()
            outputs[asking] = output
            setRead([entry], true)
            answered = Answered(asking: asking, next: next)
        } catch let error as APIError {
            for image in uploads { await client.feedDiscardUpload(image.uploadID) }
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

    // MARK: - Unified Feed (#106)

    /// Messages sent from here that their machine has yet to list, by `FeedThread.key`.
    @Published private(set) var sentMessages: [String: [FeedMessage]] = [:] { didSet { contentChanged() } }
    /// Messages sent from here that wait for their reply: the Feed reads every 2 s meanwhile.
    @Published private(set) var awaiting = FeedAwaiting()

    /// The filter's cards as threads in the owner's four buckets, each newest event first.
    var threads: [FeedThread] {
        if case .feed = filter { return cachedThreads().threads(for: filter) { FeedThreads.threads(picked, messages: allMessages, orders: orders) } }
        return cachedThreads().all
    }

    /// Every served card's thread and message, built once for what they are built from. The
    /// Feed and an open card read them several times a redraw (buckets, timeline, the card's
    /// thread); building them each time made every redraw cost a few full builds.
    private final class ThreadCache {
        let builtAt = Date()
        let messages: [String: [FeedMessage]]
        let all: [FeedThread]
        lazy var byKey = Dictionary(all.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        private var filtered: [Filter: [FeedThread]] = [:]
        init(messages: [String: [FeedMessage]], all: [FeedThread]) { (self.messages, self.all) = (messages, all) }
        func threads(for filter: Filter, _ build: () -> [FeedThread]) -> [FeedThread] {
            if let threads = filtered[filter] { return threads }
            let threads = build()
            filtered[filter] = threads
            return threads
        }
    }
    /// Dropped when `entries`, `machines` or `sentMessages` change.
    private var threadCache: ThreadCache?
    private let threadMemory = FeedThreadMemory()

    /// `entries`, `machines` or `sentMessages` changed: what was built from them is built again,
    /// and a search still running or already answered is made again.
    private func contentChanged() {
        threadCache = nil
        if !FeedSearch.words(query).isEmpty { find(query) }
    }

    // ponytail: a card's bucket also moves with the clock (a question past its deadline), so a
    // cache older than 10 s is built again at the next read; a timer per deadline if that lags.
    private func cachedThreads() -> ThreadCache {
        if let cache = threadCache, Date().timeIntervalSince(cache.builtAt) < 10 { return cache }
        let messages = buildMessages()
        let cache = ThreadCache(messages: messages, all: FeedThreads.threads(entries, messages: messages, orders: orders, memory: threadMemory))
        threadCache = cache
        return cache
    }

    /// What the owner searches for. Not published: what is typed redraws its field alone.
    private(set) var query = ""
    /// The cards that match it, by thread `key`: while set, the timeline shows those, in any
    /// bucket and source, read or not. Nil without a search, and until the first answer.
    @Published private(set) var found: Set<String>?
    var searching: Bool { found != nil }
    private let searcher = FeedSearcher()
    private var search: Task<Void, Never>?

    /// Searches every card for `query` off the main thread, once the typing rests.
    func find(_ query: String) {
        self.query = query
        search?.cancel()
        guard !FeedSearch.words(query).isEmpty else {
            if found != nil { found = nil }
            return
        }
        search = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await searchNow()
        }
    }

    private func searchNow() async {
        let cards = cachedThreads().all.map {
            FeedSearcher.Card(thread: $0, messages: allMessages[$0.key] ?? [], version: threadMemory.version($0.key))
        }
        let keys = await searcher.search(query, in: cards)
        // Cancelled by another letter, or by a change to what it searched.
        if !Task.isCancelled, keys != found { found = keys }
    }

    /// The timeline shows buckets: for All, one source, or a search.
    var showsBuckets: Bool { searching || filter.isTimeline }

    /// The timeline's buckets, empty ones left out. Settled threads the owner has read stay
    /// out while read cards are hidden, as the timeline always did, except in a search.
    var buckets: [(bucket: FeedBucket, threads: [FeedThread])] {
        guard showsBuckets else { return [] }
        let shown: [FeedThread]
        if let found {
            shown = cachedThreads().all.filter { found.contains($0.key) }
        } else {
            shown = threads.filter { $0.bucket != .settled || isShown($0) }
        }
        return FeedBucket.allCases.compactMap { bucket in
            let threads = shown.filter { $0.bucket == bucket }
            return threads.isEmpty ? nil : (bucket, threads)
        }
    }

    /// The thread an entry belongs to, as the timeline has it.
    func thread(_ entry: FeedEntry) -> FeedThread? {
        // Ranked among all of the feed's threads, as the timeline ranks them.
        cachedThreads().byKey[FeedThreads.key(entry)]
    }

    // MARK: The owner's order (`feed.order`)

    /// The owner's orders as the machines keep them: the priorities the badges show.
    var orders: [String: FeedOrder] {
        var orders: [String: FeedOrder] = [:]
        for (machine, served) in machines {
            for order in served.orders ?? [] { orders[FeedThreads.orderKey(machine: machine, source: order.source)] = order }
        }
        return orders
    }

    // MARK: New card (`feed.create`)

    /// The machines that take a new card: those whose herdr keeps requests, read over the
    /// connection they are saved with.
    struct Machine: Identifiable, Hashable {
        /// `SavedHost.id.uuidString`.
        let id: String
        let label: String
    }

    var createHosts: [Machine] {
        #if DEBUG
        if FeedMock.listing != nil { return [Machine(id: FeedMock.machine, label: "Mock")] }
        #endif
        return SavedHostsStore.shared.hosts.map { Machine(id: $0.id.uuidString, label: $0.label) }
            .filter { machines[$0.id]?.requests != nil && current($0.id) }
    }

    /// The sources a machine serves: what a new card can go to there.
    func sources(on machine: String?) -> [String] {
        (machine.flatMap { machines[$0]?.sources } ?? []).sorted()
    }

    /// Asks `source` on `machine` to take something on. Returns whether it went.
    func create(on machine: String, source: String, title: String, body: String, images: [FeedAttachment] = []) async -> Bool {
        #if DEBUG
        if FeedMock.listing != nil {
            machines[machine]?.requests?.insert(FeedRequest(request: UUID().uuidString, source: source, title: title, body: body,
                                                            at: ISO8601DateFormatter().string(from: Date())), at: 0)
            merge()
            return true
        }
        #endif
        guard current(machine), let client = FleetClients.shared.feedClient(forMachine: machine) else {
            failure = Failure(title: "Not sent", message: "This machine is no longer saved on this device as it was read.")
            return false
        }
        var uploads: [HerdrClient.FeedImageRef] = []
        do {
            uploads = try await upload(images, to: client)
            let request = try await client.feedCreate(source: source, title: title, body: body, images: uploads)
            await FeedImageLoader.keep(images.map(\.data))
            // On top of 进行中 at once; the Feed reads every 2 s for a minute so the card its
            // source publishes for it takes its place as soon as it is listed.
            machines[machine]?.requests?.insert(request, at: 0)
            merge()
            Task { await load(fresh: true) }
            return true
        } catch {
            for image in uploads { await client.feedDiscardUpload(image.uploadID) }
            failure = Failure(title: "Not sent", message: Self.describe(error))
        }
        return false
    }

    /// Whether the card's machine keeps the owner's messages (`feed.discuss`).
    /// Only the card its machine lists now, as shown: a starred or kept copy may name an id
    /// asked again since. A kept round without a generation names its question by id alone,
    /// which may be a newer asking, so it takes none. A request no card has taken on yet takes
    /// them too, and the card that takes it on shows them (`FeedThreads.followingRequests`).
    func takesDiscussion(_ entry: FeedEntry) -> Bool {
        guard current(entry.machine), machines[entry.machine ?? ""]?.messages != nil,
              let listed = self.entry(entry.asking), listed.shown == entry.shown else { return false }
        return entry.question?.generation != nil || !entry.isKept
    }

    /// The owner's messages about a thread's card, oldest first: what its machine lists, and
    /// what was sent from here since.
    func messages(_ thread: FeedThread) -> [FeedMessage] { allMessages[thread.key] ?? [] }

    /// Every card's messages by `FeedThread.key`, as `messages` gives them.
    private var allMessages: [String: [FeedMessage]] { cachedThreads().messages }

    private func buildMessages() -> [String: [FeedMessage]] {
        var all: [String: [FeedMessage]] = [:]
        for (machine, served) in machines {
            let listed = served.messages ?? []
            let old = older[machine]?.messages ?? []
            let known = old.isEmpty ? [] : Set(listed.map(FeedOlder.name))
            for message in old.filter({ !known.contains(FeedOlder.name($0)) }) + listed {
                all[FeedThreads.key(machine: machine, source: message.source, id: message.id), default: []].append(message)
            }
        }
        for (key, sent) in sentMessages {
            let tokens = Set((all[key] ?? []).map { FeedThreads.exact($0.message) })
            all[key, default: []] += sent.filter { !tokens.contains(FeedThreads.exact($0.message)) }
        }
        return FeedThreads.followingRequests(all, cards: entries)
    }


    /// Says something about a card without answering it (`feed.discuss`): on an open card a
    /// question for its agent, on an answered or settled one a follow-up. The card stays where
    /// it is. Returns whether it went.
    func discuss(_ entry: FeedEntry, text: String, images: [FeedAttachment] = []) async -> Bool {
        guard takesDiscussion(entry) else {
            failure = Failure(title: "Not sent", message: "This card is no longer in the feed as it was shown, so nothing was sent.")
            return false
        }
        #if DEBUG
        if FeedMock.listing != nil {
            await FeedImageLoader.keep(images.map(\.data))
            sentMessages[FeedThreads.key(entry), default: []].append(FeedMessage(
                source: entry.source, id: entry.questionID, message: UUID().uuidString,
                at: ISO8601DateFormatter().string(from: Date()), text: text, generation: entry.question?.generation,
                images: images.isEmpty ? nil : images.map(\.listed)))
            if let sent = sentMessages[FeedThreads.key(entry)]?.last { awaiting.add(sent.message, at: Date()) }
            return true
        }
        #endif
        guard let client = FleetClients.shared.feedClient(forMachine: entry.machine) else {
            failure = Failure(message: "The machine this card came from is no longer saved on this device.")
            return false
        }
        var uploads: [HerdrClient.FeedImageRef] = []
        do {
            uploads = try await upload(images, to: client)
            // The question's generation goes with it: herdr keeps the message with that round.
            if let sent = try await client.feedDiscuss(source: entry.source, id: entry.questionID, text: text,
                                                      generation: entry.question?.generation, images: uploads) {
                sentMessages[FeedThreads.key(entry), default: []].append(sent)
                awaiting.add(sent.message, at: Date())
            }
            await FeedImageLoader.keep(images.map(\.data))
        } catch {
            for image in uploads { await client.feedDiscardUpload(image.uploadID) }
            // An older herdr knows no card by a request's token.
            let old = entry.request != nil && (error as? APIError)?.code == "feed_card_not_found"
            failure = Failure(title: "Not sent", message: old
                ? "The herdr on this machine takes a follow-up only once a card is picked up. Update herdr there from Settings."
                : Self.describe(error))
            return false
        }
        await load(fresh: true)
        return true
    }

    /// Stages `images` on the machine for an answer, a message or a request. One that fails
    /// drops those staged before it, and throws.
    private func upload(_ images: [FeedAttachment], to client: HerdrClient) async throws -> [HerdrClient.FeedImageRef] {
        var uploads: [HerdrClient.FeedImageRef] = []
        do {
            for image in images {
                uploads.append(.init(uploadID: try await client.feedUploadImage(image.data), name: image.name))
            }
        } catch {
            for image in uploads { await client.feedDiscardUpload(image.uploadID) }
            throw error
        }
        return uploads
    }

    /// An answer went: its images are off their drafts, kept here to show at once, and the
    /// owner hears of any the machine did not keep (a herdr changed since the upload).
    private func answeredWith(_ images: [FeedAttachment], sent: [HerdrClient.FeedImageRef], kept: [FeedImage]?) async {
        guard !images.isEmpty else { return }
        deliveredImages.formUnion(images.map(\.id))
        await FeedImageLoader.keep(images.map(\.data))
        if (kept?.count ?? 0) < sent.count {
            failure = Failure(title: "Answered without images",
                              message: "The answer went, but the herdr on this machine did not keep its images. Update herdr there to send images.")
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case HerdrClient.FeedFeatureError.unsupported(let method):
            return method == "feed.upload_chunk"
                ? "The herdr on this machine can't take images yet. Update herdr there, or send it without images."
                : "The herdr on this machine predates \(method). Update herdr there from Settings."
        case HerdrClient.FeedImageError.invalid: return "An image is larger than herdr takes (5 MB)."
        case let error as APIError: return error.message
        default: return error.localizedDescription
        }
    }

    /// While the Feed is on screen: each machine's `feed.changed` events read the feed at once,
    /// and a light poll stands in on a herdr without them. A reading keeps the list, its
    /// scroll position and any draft.
    func watch() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    // Leaving the Feed cancels the wait: no reading is started then.
                    do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                    await self.load()
                }
            }
            // A message sent from here: read every 2 s until its reply lands, 3 minutes at most;
            // a request, until a card takes it on, a minute at most.
            // Leaving the Feed or the app stops it; coming back within the 3 minutes resumes it.
            // ponytail: reads every machine in scope, not just the card's; `load`'s guard keeps
            // a slow one from stacking readings.
            group.addTask {
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: FeedAwaiting.interval * 1_000_000_000) } catch { return }
                    let (reply, request) = await (self.awaitsReply(), self.awaitsRequest())
                    if reply || request { await self.load() }
                }
            }
            for host in scope { group.addTask { await self.listen(host) } }
        }
    }

    /// Drops what has its reply or is past the window (`FeedAwaiting`); true while any waits.
    private func awaitsReply() -> Bool {
        var next = awaiting
        let waits = next.settle(steps: machines.values.flatMap { $0.entries.flatMap { $0.history ?? [] } }, now: Date())
        // Published only on a change, so the open card does not redraw every 2 s.
        if next != awaiting { awaiting = next }
        return waits
    }

    /// A request sent within the last minute that no card has taken on yet.
    private func awaitsRequest() -> Bool {
        entries.contains { $0.request != nil && Date().timeIntervalSince($0.date ?? .distantPast) < 60 }
    }

    private func listen(_ host: SavedHost) async {
        // Again after a stream ends or fails, with the client for the session that serves the
        // feed now (a reading may have found another), waiting longer each time it fails at once.
        var wait: UInt64 = 5
        while !Task.isCancelled {
            if let client = FleetClients.shared.feedClient(for: host) {
                let began = Date()
                do {
                    for try await line in client.subscribe([Subscription(.feedChanged)]) {
                        if case .event(let kind, _, _) = line, kind == SubscriptionType.feedChanged.rawValue {
                            await load(fresh: true)
                        }
                    }
                } catch {
                    // A herdr that predates the event refuses it; the poll stands in meanwhile.
                }
                wait = Date().timeIntervalSince(began) > 60 ? 5 : min(wait * 2, 300)
            }
            do { try await Task.sleep(nanoseconds: wait * 1_000_000_000) } catch { return }
        }
    }

    /// An answered card is read, on every device, whatever was marked.
    /// So is an older one: it is asked for, and never counted as new.
    func isRead(_ entry: FeedEntry) -> Bool {
        entry.reply != nil || readIDs.contains(entry.id) || entry.isOlder
    }

    // MARK: New replies

    private static let repliesSeenKey = "feed.replies.seen"

    private static func savedRepliesSeen() -> FeedRepliesSeen {
        #if DEBUG
        // The fixture's replies are new at every launch.
        if FeedMock.listing != nil { return FeedRepliesSeen(since: .distantPast) }
        #endif
        if let data = UserDefaults.standard.data(forKey: repliesSeenKey),
           let saved = try? JSONDecoder().decode(FeedRepliesSeen.self, from: data) { return saved }
        let fresh = FeedRepliesSeen(since: Date())
        save(fresh)
        return fresh
    }

    private static func save(_ seen: FeedRepliesSeen) {
        #if DEBUG
        if FeedMock.listing != nil { return }
        #endif
        UserDefaults.standard.set(try? JSONEncoder().encode(seen), forKey: repliesSeenKey)
    }

    /// How many replies on the entry's card the owner has yet to see.
    func newReplies(_ entry: FeedEntry) -> Int { entry.isOlder ? 0 : thread(entry).map(newReplies) ?? 0 }
    func newReplies(_ thread: FeedThread) -> Int { repliesSeen.new(thread) }

    /// The timeline's cards with a new reply, in the order it shows them.
    var withNewReplies: [FeedThread] { threads.filter { newReplies($0) > 0 } }

    /// The owner sees the entry's card as it is now.
    func seeReplies(_ entry: FeedEntry) {
        guard !entry.isOlder, let thread = thread(entry), newReplies(thread) > 0 else { return }
        repliesSeen.see(thread)
        // Read only now, so it does not vanish under the reader while read cards are hidden.
        readSinceSettled.insert(thread.head.id)
        Self.save(repliesSeen)
    }

    /// Read, its replies included: "Mark as read".
    func markRead(_ entries: [FeedEntry]) {
        setRead(entries, true)
        entries.forEach(seeReplies)
    }

    func isStarred(_ entry: FeedEntry) -> Bool { starred.contains { $0.asking == entry.asking } }

    func setRead(_ entries: [FeedEntry], _ read: Bool) {
        // An older card is read as it is, and its machine keeps no mark for it.
        for entry in entries where !entry.isOlder {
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
    @StateObject private var open = FeedOpen()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack(path: $open.pages) {
            FeedTimeline(open: open)
            .navigationDestination(for: FeedPage.self) { page in
                // Keyed by the page: a notification tapped while another card is being read,
                // or tapped again, replaces the path's one element with a page of its own,
                // and without the key the reader on screen keeps its state, and so the card
                // it had.
                FeedReaderView(page: page).id(page)
            }
        }
        #if DEBUG
        // What a tap on a row does, for the frame test (`FeedFrameTests`); nil goes back.
        .onReceive(NotificationCenter.default.publisher(for: FeedMock.tap)) { tap in
            open.pages = (tap.object as? FeedEntry).map { [FeedPage(asking: $0.asking)] } ?? []
        }
        #endif
        .onChange(of: store.opening, initial: true) { _, opening in
            guard let opening else { return }
            store.opening = nil
            if opening.card.isEmpty {
                // A Live Activity tap that names no card closes any open reader, so the
                // unanswered cards on top of the timeline show rather than an old card.
                open.pages = []
                if !store.filter.isTimeline { store.filter = .all }
            } else {
                // The page is opened by what the notification carries, not by whichever card
                // the phone holds under that name now: it finds its card itself, by what the
                // machines list from now on (`FeedReaderView`).
                open.pages = [FeedPage(link: store.link(opening))]
                return
            }
            Task { await store.load() }
        }
        .modifier(FeedAnswerPrompts(shown: open.pages.isEmpty && !open.creating))
        .sheet(isPresented: $open.creating) { FeedCreateSheet() }
        .task {
            await store.load()
            await FeedRehearsal.run { open.pages.isEmpty }
        }
        // Live while on screen: `feed.changed`, with a light poll on a herdr without it.
        .task(id: scenePhase == .active) {
            if scenePhase == .active { await store.watch() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await store.load() }
        }
    }
}

#if targetEnvironment(macCatalyst)
/// A button of the page's bottom bar on the Mac, as the system's bar draws it.
private struct FeedBarButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: 17))
            .foregroundStyle(Palette.text.opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.3))
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
    }
}
#endif

/// Draws one card's page behind the Feed, once a launch, so the first card the owner opens
/// does not wait for what iOS sets up once (fonts, symbols, the picker, the text field).
// ponytail: one pause of 0.15-0.25 s right after launch instead of at the first tap; drawn in
// parts if it is ever felt.
@MainActor
enum FeedRehearsal {
    private static var done = false

    /// `wanted`: no card is open yet, which would have set all this up itself.
    static func run(wanted: @escaping @MainActor () -> Bool) async {
        // The timeline is drawn first.
        try? await Task.sleep(for: .milliseconds(700))
        guard !done, !Task.isCancelled else { return }
        let heads = FeedStore.shared.threads.map(\.head)
        // One that waits has the most to set up: the answer bar.
        guard let entry = heads.first(where: { $0.isPending() }) ?? heads.first,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.keyWindow != nil })
        else { return }
        done = true
        // In the default mode: never in the middle of a scroll.
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { if wanted() { draw(entry, in: scene) } }
        }
    }

    /// In a window of its own under the app's: only a page in a window is set up whole.
    static func draw(_ entry: FeedEntry, in scene: UIWindowScene) {
        let under = UIWindow(windowScene: scene)
        under.windowLevel = .normal - 1
        under.isUserInteractionEnabled = false
        under.accessibilityElementsHidden = true
        under.rootViewController = UIHostingController(
            rootView: NavigationStack { FeedReaderView(page: FeedPage(asking: entry.asking), rehearsal: true) })
        under.isHidden = false
        under.layoutIfNeeded()
        CATransaction.flush()
        DispatchQueue.main.async {
            under.isHidden = true
            under.rootViewController = nil
            under.windowScene = nil
        }
    }
}

/// The pages open over the timeline. The timeline opens them and does not observe them: opening
/// or closing a card does not redraw the list under it.
@MainActor
final class FeedOpen: ObservableObject {
    @Published var pages: [FeedPage] = []
    @Published var creating = false
}

private struct FeedTimeline: View {
    @ObservedObject private var store = FeedStore.shared
    let open: FeedOpen

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .background(Palette.ground)
        .toolbar(.hidden, for: .navigationBar)
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 6) {
            titleBar
            FeedSearchField()
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private var titleBar: some View {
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
            if !store.createHosts.isEmpty {
                Button { open.creating = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .gramGlass(Capsule())
                .keyboardShortcut("n", modifiers: .command)
                .accessibilityLabel("New card")
                .accessibilityIdentifier("feed-new-card")
            }
            let unread = store.visible.filter { !store.isRead($0) || store.newReplies($0) > 0 }
            Button {
                store.markRead(unread)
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
        } else if store.sources.isEmpty, !store.hasOlder {
            emptyFeeds
        } else {
            timeline
        }
    }

    /// A lazy stack where its rows can be swiped (iOS 27), which puts a row on screen in well
    /// under the time a `List` needs: a `List` drops a frame for nearly every row it makes,
    /// however simple the row.
    private var timeline: some View {
        Group {
            if #available(iOS 27.0, *) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) { rows }
                }
                .swipeActionsContainer()
            } else {
                List { rows }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .modifier(NoTopScrollEdgeEffect())
        .refreshable { store.settle(); await store.load() }
    }

    @ViewBuilder private var rows: some View {
        let buckets = store.buckets
        let entries = store.visible
        Group {
            if store.showsBuckets, !store.searching { newRepliesRow }
            if store.showsBuckets {
                ForEach(buckets, id: \.bucket) { group in
                    if group.bucket == .settled {
                        // Grouped by day, newest activity first; the bucket's name over its first day.
                        let days = threadDays(group.threads)
                        ForEach(Array(days.enumerated()), id: \.element.day) { index, day in
                            Section {
                                ForEach(day.threads) { thread in settledRow(thread) }
                            } header: {
                                sectionHeader(index == 0 ? "\(group.bucket.title) (\(group.threads.count)) · \(day.day)" : day.day,
                                              tint: Palette.textFaint)
                                    .accessibilityIdentifier(index == 0 ? "feed-bucket-settled" : "feed-day")
                            }
                        }
                    } else {
                        let longest = longestBlock(group.threads)
                        Section {
                            ForEach(group.threads) { thread in
                                activeRow(thread, longest: thread.id == longest)
                            }
                        } header: {
                            sectionHeader("\(group.bucket.title) (\(group.threads.count))", tint: tint(group.bucket))
                                .accessibilityIdentifier("feed-bucket-\(group.bucket)")
                        }
                    }
                }
            } else {
                // Answered cards are in the order of the answers, so under the day of the answer.
                ForEach(days(entries, by: store.filter == .answered ? { $0.reply?.at } : { $0.date }), id: \.day) { day in
                    Section {
                        ForEach(day.entries, id: \.asking) { entry in row(entry) }
                    } header: {
                        sectionHeader(day.day, tint: Palette.textFaint)
                    }
                }
            }
            if store.showsBuckets ? buckets.isEmpty : entries.isEmpty {
                Text(store.searching ? "没有匹配的卡片。"
                     : store.filter == .starred ? "Star an item to keep it here."
                     : store.filter == .answered ? "A card you answer stays here."
                     : store.hiddenReadCount > 0 ? "All caught up."
                     : "Nothing here yet.")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .feedRow(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
            }
            if store.hasOlder {
                Button { Task { await store.loadOlder() } } label: {
                    Group {
                        if store.loadingOlder {
                            ProgressView().tint(Palette.textDim)
                        } else {
                            Text(verbatim: "Show 50 older").font(Typography.app(15, .semibold))
                        }
                    }
                    .foregroundStyle(Palette.brand)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.loadingOlder)
                .feedRow(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                .accessibilityIdentifier("feed-show-older")
            }
            if !store.searching, store.filter.isTimeline, store.hiddenReadCount > 0 || (store.showRead && entries.contains(where: store.isRead)) {
                Button { store.showRead.toggle() } label: {
                    Text(verbatim: store.showRead ? "Hide read" : "Show \(store.hiddenReadCount) read")
                        .font(Typography.app(15, .semibold))
                        .foregroundStyle(Palette.brand)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .feedRow(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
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
                .feedRow(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
            }
        }
    }

    /// Over the buckets while a card has a new reply, which may be far down in a lower one:
    /// how many cards, and a tap opens the first.
    @ViewBuilder
    private var newRepliesRow: some View {
        let cards = store.withNewReplies
        if let first = cards.first {
            Button { open.pages.append(FeedPage(asking: first.head.asking)) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.fill").font(.system(size: 13, weight: .semibold))
                    Text(verbatim: "\(cards.count) 张卡片有新回复").font(Typography.app(15, .semibold))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Palette.brand)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Palette.brand.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .feedRow(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .accessibilityIdentifier("feed-new-replies")
        }
    }

    private func tint(_ bucket: FeedBucket) -> Color {
        switch bucket {
        case .needsYou: return Palette.waiting
        case .blocked: return Palette.died
        case .moving: return Palette.brand
        case .settled: return Palette.textFaint
        }
    }

    /// A row of buckets 1–3: the question card with its buttons, or the workstream's line.
    private func activeRow(_ thread: FeedThread, longest: Bool) -> some View {
        let entry = thread.head
        return FeedActiveRow(thread: thread, pending: entry.isPending(), read: store.isRead(entry),
                             newReplies: store.newReplies(thread), sending: store.sending.contains(entry.asking),
                             longest: longest, starred: store.isStarred(entry), minute: store.clockDrawn, open: open)
    }

    /// The thread blocked longest, when more than one is really blocked (not a scheduled wait).
    private func longestBlock(_ shown: [FeedThread]) -> String? {
        let blocked = shown.filter { $0.bucket == .blocked && $0.work?.until == nil && $0.work?.blockedSince != nil }
        guard blocked.count > 1 else { return nil }
        return blocked.min { $0.work!.blockedSince! < $1.work!.blockedSince! }?.id
    }

    /// A settled thread: the card's row and one line about its thread.
    private func settledRow(_ thread: FeedThread) -> some View {
        row(thread.head, thread: thread)
    }

    private struct ThreadDay { let day: String; var threads: [FeedThread] }

    private func threadDays(_ threads: [FeedThread]) -> [ThreadDay] {
        var result: [ThreadDay] = [], names = FeedDayNames()
        for thread in threads {
            let day = names.day(thread.updatedAt)
            if result.last?.day == day {
                result[result.count - 1].threads.append(thread)
            } else {
                result.append(ThreadDay(day: day, threads: [thread]))
            }
        }
        return result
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

    private func row(_ entry: FeedEntry, thread: FeedThread? = nil) -> some View {
        let newReplies = thread.map(store.newReplies) ?? store.newReplies(entry)
        return FeedSettledRow(entry: entry, thread: thread, read: store.isRead(entry) && newReplies == 0,
                              starred: store.isStarred(entry), newReplies: newReplies, output: store.outputs[entry.asking],
                              minute: store.clockDrawn, open: open)
    }

    private struct Day { let day: String; var entries: [FeedEntry] }

    /// Consecutive entries under their day ("Today", "Yesterday", a weekday, a date).
    private func days(_ entries: [FeedEntry], by date: (FeedEntry) -> Date?) -> [Day] {
        var result: [Day] = [], names = FeedDayNames()
        for entry in entries {
            let day = names.day(date(entry))
            if result.last?.day == day {
                result[result.count - 1].entries.append(entry)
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

private extension View {
    /// A row of the timeline: its insets, and the hairline under it. In the lazy stack they are
    /// drawn here, in a `List` (before iOS 27) by the list.
    @ViewBuilder func feedRow(_ insets: EdgeInsets, line: Bool = false) -> some View {
        if #available(iOS 27.0, *) {
            padding(insets)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) {
                    if line {
                        // From where the text starts, past the unread dot.
                        Palette.hairlineQuiet.frame(height: 0.5).padding(.leading, 26).padding(.trailing, 16)
                    }
                }
        } else {
            listRowInsets(insets)
                .listRowBackground(Palette.ground)
                .listRowSeparator(line ? .automatic : .hidden)
                .listRowSeparatorTint(Palette.hairlineQuiet)
        }
    }
}

/// A row of buckets 1–3. Compared by what it shows, so that a reading redraws the rows it
/// changed and not every row on screen. `minute` redraws the ages on it.
private struct FeedActiveRow: View, Equatable {
    let thread: FeedThread
    let pending, read: Bool
    let newReplies: Int
    let sending, longest, starred: Bool
    let minute: Date
    let open: FeedOpen

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.pending == b.pending && a.read == b.read && a.newReplies == b.newReplies && a.sending == b.sending
            && a.longest == b.longest && a.starred == b.starred && a.minute == b.minute && a.thread == b.thread
    }

    var body: some View {
        let entry = thread.head
        let store = FeedStore.shared
        let openCard = { open.pages.append(FeedPage(asking: entry.asking)) }
        Group {
            if pending {
                FeedAskCard(entry: entry, thread: thread, newReplies: newReplies, sending: sending,
                            onOpen: openCard, onReply: { open.pages.append(FeedPage(asking: entry.asking, replying: true)) },
                            onChoose: { store.choose(entry, $0, text: nil) })
                    .feedRow(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            } else {
                Button(action: openCard) {
                    FeedWorkRow(thread: thread, read: read, newReplies: newReplies, longest: longest)
                }
                .buttonStyle(.plain)
                .feedRow(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 16), line: true)
            }
        }
        .contextMenu {
            Button { store.toggleStar(entry) } label: {
                Label(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star")
            }
        }
    }
}

/// A row of 已读与完成, Starred or Answered: the card, and of a settled thread one line about it.
/// Compared as `FeedActiveRow` is.
private struct FeedSettledRow: View, Equatable {
    let entry: FeedEntry
    let thread: FeedThread?
    let read, starred: Bool
    let newReplies: Int
    let output: String?
    let minute: Date
    let open: FeedOpen

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.read == b.read && a.starred == b.starred && a.newReplies == b.newReplies && a.output == b.output
            && a.minute == b.minute && a.entry == b.entry && a.thread == b.thread
    }

    var body: some View {
        let store = FeedStore.shared
        Button { open.pages.append(FeedPage(asking: entry.asking)) } label: {
            FeedRow(entry: entry, read: read, starred: starred, newReplies: newReplies, output: output, summary: thread.flatMap(feedThreadSummary))
        }
        .buttonStyle(.plain)
        .feedRow(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 16), line: true)
        .swipeActions(edge: .leading) {
            // An answered card stays read, and so does an older one.
            if (entry.reply == nil && !entry.isOlder) || newReplies > 0 {
                Button { if read { store.setRead([entry], false) } else { store.markRead([entry]) } } label: {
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
            if (entry.reply == nil && !entry.isOlder) || newReplies > 0 {
                Button { if read { store.setRead([entry], false) } else { store.markRead([entry]) } } label: {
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
}

/// Search across every card, whatever the timeline shows (`FeedStore.find`).
private struct FeedSearchField: View {
    @State private var query = FeedStore.shared.query

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.textFaint)
            TextField("搜索卡片", text: $query)
                .font(Typography.app(15))
                .foregroundStyle(Palette.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("feed-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Palette.textFaint)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("feed-search-clear")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onChange(of: query) { _, query in FeedStore.shared.find(query) }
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

/// Names of the days of a list in time order ("Today", a weekday, a date): one is worked out
/// for each day, not for each card.
private struct FeedDayNames {
    private var last: (interval: DateInterval, name: String)?

    mutating func day(_ date: Date?) -> String {
        guard let date else { return "Undated" }
        if let last, date >= last.interval.start, date < last.interval.end { return last.name }
        let name = GramDates.separator(for: date).day
        last = Calendar.current.dateInterval(of: .day, for: date).map { ($0, name) }
        return name
    }
}

/// A card's source and time, as the timeline and the cards set them above the title.
private struct FeedMeta: View {
    let entry: FeedEntry
    var starred = false
    var newReplies = 0

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: ([FeedStore.shared.machineLabel(entry), entry.source].compactMap { $0 }
                .joined(separator: " · ")).uppercased())
                .font(Typography.app(11, .semibold))
                .kerning(0.6)
                .lineLimit(1)
            if let date = entry.date {
                Text(verbatim: feedClock(date))
                    .font(Typography.app(12))
            }
            Spacer(minLength: 0)
            if let expires = entry.expires, entry.isPending() {
                Text(verbatim: "Until " + feedTime(expires))
                    .font(Typography.app(12))
                    .foregroundStyle(Palette.waiting)
            }
            if newReplies > 0 { FeedNewReplyBadge(count: newReplies) }
            if starred {
                Image(systemName: "star.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.waiting)
            }
        }
        .foregroundStyle(Palette.textFaint)
    }
}

/// "新回复": replies on the card this device has yet to show.
private struct FeedNewReplyBadge: View {
    let count: Int

    var body: some View {
        // Not a Label: a List gives its icon a wide column.
        HStack(spacing: 4) {
            Image(systemName: "bubble.left.fill").font(.system(size: 10, weight: .bold)).accessibilityHidden(true)
            Text(verbatim: count > 1 ? "\(count) 条新回复" : "新回复")
        }
        .font(Typography.app(12, .bold))
        .foregroundStyle(Palette.ground)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Palette.brand))
        .accessibilityIdentifier("feed-new-reply")
    }
}

/// A time today, or the day and the time.
private func feedTime(_ date: Date) -> String {
    Calendar.current.isDateInToday(date)
        ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
}

/// `feedTime` with the zone (PST/PDT on the owner's phone): what the Unified Feed's times
/// say, on both platforms.
func feedClock(_ date: Date) -> String {
    Calendar.current.isDateInToday(date)
        ? date.formatted(.dateTime.hour().minute().timeZone(.specificName(.short)))
        : date.formatted(.dateTime.month(.abbreviated).day().hour().minute().timeZone(.specificName(.short)))
}

/// A settled thread in one line: `第2轮 · 5 步 · 最新：merged · w12 · 2:03 PM PST`.
private func feedThreadSummary(_ thread: FeedThread) -> String? {
    let steps = thread.steps
    var parts: [String] = []
    if thread.round > 1 { parts.append("第\(thread.round)轮") }
    if !steps.isEmpty { parts.append("\(steps.count) 步") }
    if let last = steps.max(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }) {
        parts.append("最新：" + [last.kind, last.by, last.date.map(feedClock)].compactMap { $0 }.joined(separator: " · "))
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
}

/// `#2`: a workstream's place among the owner's priorities.
private struct FeedPriorityBadge: View {
    let priority: Double?

    var body: some View {
        if let priority {
            Text(verbatim: "#" + (Int(exactly: priority).map(String.init) ?? String(priority)))
                .font(Typography.app(12, .bold))
                .foregroundStyle(Palette.text)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Palette.surfaceRaised))
                .accessibilityLabel("Priority \(priority.formatted())")
        }
    }
}

private struct FeedChip: View {
    let text: String
    var tint: Color = Palette.textDim

    var body: some View {
        Text(verbatim: text)
            .font(Typography.app(12, .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .overlay(Capsule().strokeBorder(tint.opacity(0.5)))
    }
}

/// A workstream in 需要你 (blocked on the owner, no question), 卡在别处 or 进行中: who or
/// what it waits on and for how long, or its last verified progress, with its agent, ETA
/// and what is next. Ages stay live.
private struct FeedWorkRow: View {
    let thread: FeedThread
    let read: Bool
    let newReplies: Int
    let longest: Bool

    var body: some View {
        let entry = thread.head
        let work = thread.work
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(read && newReplies == 0 ? Color.clear : Palette.brand)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                FeedMeta(entry: entry, newReplies: newReplies)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    FeedPriorityBadge(priority: thread.priority)
                    Text(verbatim: entry.title)
                        .font(Typography.app(17, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(3)
                }
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    status(thread, now: context.date)
                }
                if let next = work?.next, thread.bucket == .moving {
                    Text(verbatim: "下一步：" + next)
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let agent = work?.agent {
                        Label(agent, systemImage: "person.crop.circle")
                            .font(Typography.app(12))
                            .foregroundStyle(Palette.textFaint)
                            .lineLimit(1)
                    }
                    if let eta = work?.eta, thread.bucket == .moving { FeedChip(text: "ETA " + eta) }
                    if longest { FeedChip(text: "最久", tint: Palette.died) }
                    if thread.round > 1 { FeedChip(text: "第\(thread.round)轮") }
                }
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("feed-work-\(entry.cardID)")
    }

    @ViewBuilder
    private func status(_ thread: FeedThread, now: Date) -> some View {
        let work = thread.work
        let receiptOwed = ([thread.head] + thread.members).last { $0.state == .overdue || $0.state == .failed }
        if thread.bucket == .moving, let progress = work?.progress {
            // Grey once the last verified progress is 4 h old: a "moving" claim to doubt.
            let stale = work?.progressAt.map { now.timeIntervalSince($0) > 4 * 3600 } ?? true
            line("arrow.forward.circle", progress + (work?.progressAt.map { " · " + feedClock($0) } ?? ""),
                 stale ? Palette.textFaint : Palette.done)
        } else if thread.bucket == .moving, ([thread.head] + thread.members).contains(where: { $0.state == .answeredWaiting }) {
            line("hourglass", "已回答，agent 处理中", Palette.textDim)
        } else if thread.bucket == .moving {
            line("arrow.forward.circle", "进行中 · 未报进展", Palette.textFaint)
        } else if let until = work?.until {
            line("clock", "等到 " + feedClock(until), Palette.textDim)
        } else if let owed = receiptOwed {
            let who = owed.asker.map { $0.agent.isEmpty ? $0.paneID : $0.agent } ?? "asker"
            let since = owed.reply?.at.map { " · " + FeedTime.span(now.timeIntervalSince($0)) } ?? ""
            line(owed.state == .failed ? "xmark.octagon" : "exclamationmark.circle",
                 (owed.state == .failed ? "\(who) 没能完成" : "等 \(who) 回执") + since, Palette.waiting)
        } else if let on = work?.blockedOn {
            line("hand.raised", on + (work?.blockedSince.map { " · " + FeedTime.span(now.timeIntervalSince($0)) } ?? ""),
                 Palette.died)
        } else if let problem = thread.head.problem {
            line("exclamationmark.triangle", problem, Palette.died)
        }
    }

    private func line(_ icon: String, _ text: String, _ tint: Color) -> some View {
        Label { Text(verbatim: text).lineLimit(2) } icon: { Image(systemName: icon).font(.system(size: 12)) }
            .font(Typography.app(14, .medium))
            .foregroundStyle(tint)
    }
}

/// How long ago, in a few letters: "12 min. ago".
private func feedAgo(_ date: Date) -> String {
    // A machine's clock a little ahead of the phone's must not read "in 5 sec.".
    min(date, Date()).formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
}

/// The preview line under a card's title: its summary, or its body as plain text. Kept by
/// text: making one parses the whole body's markdown and links, on every redraw of its row.
@MainActor
private func feedPreview(_ entry: FeedEntry) -> String {
    FeedPreviews.byText.value(for: .init(text: entry.summary ?? entry.body, markdown: entry.summary == nil)) {
        // The start alone: the rows show three lines of it, and a digest's body is 80 kB.
        (entry.summary ?? ChatMessageText.plain(String(entry.body.prefix(1500))))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

@MainActor
private enum FeedPreviews {
    struct Key: Hashable { let text: String, markdown: Bool }
    static var byText = ChatMarkdownCache.BoundedCache<Key, String>(limit: 1000)
}

/// A card waiting for the owner, in "Needs you": its buttons sit on the card, and under them
/// always a reply field, so the owner can answer in their own words when none of the card's
/// choices is the one they want. A tap on it opens the card with the keyboard up: what is
/// written, and its draft, live on the card's page alone.
private struct FeedAskCard: View {
    let entry: FeedEntry
    var thread: FeedThread? = nil
    var newReplies = 0
    let sending: Bool
    let onOpen: () -> Void
    let onReply: () -> Void
    let onChoose: (FeedAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FeedMeta(entry: entry, newReplies: newReplies)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                FeedPriorityBadge(priority: thread?.priority)
                if let round = thread?.round, round > 1 { FeedChip(text: "第\(round)轮", tint: Palette.waiting) }
                Text(verbatim: entry.title)
                    .font(Typography.app(17, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(3)
            }
            let preview = feedPreview(entry)
            if !preview.isEmpty, preview != entry.title {
                Text(verbatim: preview)
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(3)
            }
            // One collapsed line about the round before: what the owner said, and how much
            // happened since.
            if let thread, let previous = thread.previous, let answer = previous.replySummary {
                let since = thread.steps.filter { ($0.date ?? .distantPast) > (previous.reply?.at ?? .distantFuture) }.count
                Text(verbatim: "上次（\(previous.reply?.at.map(feedClock) ?? "")）你回答「\(answer)」" + (since > 0 ? " → \(since) 步" : ""))
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
                    .accessibilityIdentifier("feed-previous-round")
            }
            FeedImagesRow(entry: entry)
            if !entry.actions.isEmpty || sending {
                FeedActionButtons(entry: entry, sending: sending, onChoose: onChoose)
                    .padding(.top, 6)
            }
            Button(action: onReply) {
                Text(verbatim: entry.replyPlaceholder ?? "Reply")
                    .font(Typography.app(16))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.borderless)
            .disabled(sending)
            .accessibilityHint("Opens the card to write a reply")
            .padding(.top, 4)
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

/// A card's actions, every label read whole (`FeedActionLayout`). A few short ones are pills
/// that wrap onto a new row; long ones, or three or more, are full-width rows, one per action,
/// with Ask agent on a row of its own under them. The first action is filled with
/// ink (the design's acting control), the rest quiet, a destructive one in red.
private struct FeedActionButtons: View {
    let entry: FeedEntry
    let sending: Bool
    let onChoose: (FeedAction) -> Void
    /// Opens the agent to ask about the card (the reader, when there is one to ask).
    var onAsk: (() -> Void)?
    /// The most height the stacked rows take before they scroll: the card's page passes it,
    /// so many long choices never crowd out the card and its text field.
    var stackCap: CGFloat?
    @State private var rowsHeight: CGFloat = 0

    var body: some View {
        Group {
            if FeedActionLayout(labels: entry.actions.map(\.label)) == .stacked {
                VStack(alignment: .leading, spacing: 10) {
                    if let stackCap {
                        // As tall as the rows, up to the cap; past it they scroll.
                        ScrollView {
                            rows.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        // Gives up height first when the bar around it is short of room.
                        .frame(minHeight: min(rowsHeight, 44), maxHeight: min(rowsHeight, stackCap))
                    } else {
                        rows
                    }
                    if sending || onAsk != nil {
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            footer
                        }
                    }
                }
            } else {
                FlowWrapLayout(spacing: 8) {
                    ForEach(Array(entry.actions.enumerated()), id: \.element.id) { index, action in
                        pill(action.label, primary: index == 0 && !action.isDestructive,
                             destructive: action.isDestructive) { onChoose(action) }
                    }
                    footer
                }
            }
        }
        .disabled(sending)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(entry.actions.enumerated()), id: \.element.id) { index, action in
                row(action, primary: index == 0 && !action.isDestructive)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if sending { ProgressView().controlSize(.small).tint(Palette.textDim).frame(minHeight: 38) }
        if let onAsk {
            Button(action: onAsk) {
                Label("Ask agent", systemImage: "bubble.left.and.text.bubble.right")
                    .font(Typography.app(15, .semibold))
                    .foregroundStyle(Palette.brand)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("feed-ask-agent")
        }
    }

    private func pill(_ label: String, primary: Bool, destructive: Bool, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button(action: action) {
            Text(verbatim: label)
                .font(Typography.app(15, .semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(primary ? Palette.ground : destructive ? Palette.died : Palette.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 38)
                .background(shape.fill(primary ? Palette.text : Palette.surfaceRaised))
                .contentShape(shape)
        }
        .buttonStyle(.borderless)
    }

    private func row(_ action: FeedAction, primary: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let destructive = action.isDestructive
        return Button { onChoose(action) } label: {
            Text(verbatim: action.label)
                .font(Typography.app(15, .semibold))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(primary ? Palette.ground : destructive ? Palette.died : Palette.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(shape.fill(primary ? Palette.text : destructive ? Palette.died.opacity(0.12) : Palette.surfaceRaised))
                .overlay(shape.strokeBorder(primary ? .clear : destructive ? Palette.died.opacity(0.35) : Palette.hairlineQuiet))
                .contentShape(shape)
        }
        .buttonStyle(.borderless)
    }
}

/// Offers its view at most `cap` of the height it is offered, and is as tall as the view
/// then is: unlike `frame(maxHeight:)`, which takes the whole cap.
private struct HeightCap: Layout {
    var cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width,
                                                      height: min(proposal.height ?? .infinity, cap))) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Lays its views out left to right, starting a new row when the next one does not fit. A view
/// wider than the row is offered the row's width, so a long label wraps inside its button.
private struct FlowWrapLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for (subview, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    /// Each view's frame, centred on its row's middle.
    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var rowStart = 0, x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        func endRow() {
            for i in rowStart..<frames.count { frames[i].origin.y = y + (rowHeight - frames[i].height) / 2 }
            y += rowHeight + spacing
            rowStart = frames.count; x = 0; rowHeight = 0
        }
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { endRow() }
            frames.append(CGRect(origin: CGPoint(x: x, y: 0), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        if rowStart < frames.count { endRow() }
        return frames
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
            // Selectable on the card's own page, where it is whole.
            Text(verbatim: text).lineLimit(lines).selectableAtRest(lines == nil)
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
    var newReplies = 0
    let output: String?
    var summary: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(read ? Color.clear : Palette.brand)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                FeedMeta(entry: entry, starred: starred, newReplies: newReplies)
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
                FeedImagesRow(entry: entry, height: 56)
                FeedStatusLine(entry: entry, output: output)
                if let summary {
                    Text(verbatim: summary)
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                }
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
    /// From a notification: what it named. The page finds its card by it (`FeedStore.linked`).
    var link: FeedStore.Link?
    /// Opened from a card's reply field: the page's own field takes the keyboard.
    var replying = false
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
/// A page opened by a notification becomes the page of the asking it was about as soon as
/// that card is known (`FeedStore.linked`), and is from then on like one opened from a row.
/// Until then, and when no card or more than one fits, it takes no answer and says why: the
/// answer bar is drawn for `pinned` alone.
struct FeedReaderView: View {
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// The page is on screen: not under another tab.
    @State private var onScreen = false
    /// The asking this page is of: the row's it was opened from, then whichever the owner
    /// pages to. Nil on a notification's page until its card is known.
    @State private var pinned: FeedAsking?
    /// The notification that opened the page.
    private let link: FeedStore.Link?
    /// The card as its machine last listed it, for when it leaves the feed.
    @State private var last: FeedEntry?
    /// The agent whose page is open over the card, to ask about it.
    @State private var asking: FeedAskTarget?
    /// On an open card: deciding it (the answer bar), or discussing it with its agent.
    @State private var discussing = false
    /// The card's page's height above the keyboard: the answer bar takes at most part of it.
    @State private var readerHeight: CGFloat = 0
    /// Each card's draft: its reply and its message to its agent.
    @State private var drafts = Drafts()

    /// A draft is for one card as it reads: its asking and its words. A card rewritten under
    /// its id (no generation) is another question, and starts with an empty draft.
    private struct DraftKey: Hashable {
        let asking: FeedAsking
        let shown: [[UInt8]]
    }

    /// Not observed by the page: a keystroke redraws the bar that observes its draft, never
    /// the card above it (its markdown, history and images).
    private final class Drafts {
        var boxes: [DraftKey: FeedDraftBox] = [:]
    }

    /// The draft of this card as it reads now, alone: a message that is sent after the owner
    /// paged on, or after the card was rewritten, clears the draft it was written in.
    private func draft(_ entry: FeedEntry) -> FeedDraftBox {
        let key = DraftKey(asking: entry.asking, shown: entry.shown)
        if let box = drafts.boxes[key] { return box }
        let box = FeedDraftBox()
        drafts.boxes[key] = box
        return box
    }

    /// The page's reply field takes the keyboard once, on the card it was opened to answer.
    @State private var startsTyping: Bool

    /// Laid out once where nobody sees it (`FeedRehearsal`): nothing is read or asked.
    private let rehearsal: Bool

    init(page: FeedPage, rehearsal: Bool = false) {
        self.rehearsal = rehearsal
        _pinned = State(initialValue: page.asking)
        _startsTyping = State(initialValue: page.replying)
        link = page.link
    }

    /// Why the page takes no answer.
    private struct Doubt: Equatable {
        let text: String
        var checking = false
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
        if let entry = store.linked(link) { return (entry, nil) }
        let checking = Doubt(text: "Checking which card this notification is about…", checking: true)
        switch store.match(link) {
        case .card(let entry):
            return (entry, checking)
        case _ where !store.hasRead(since: link):
            return (nil, checking)
        case .gone(let now):
            return (now, Doubt(text: "The question this notification was about is not in the feed now: it was asked again or withdrawn, or its machine could not be read. Open the Feed to see what waits."))
        case .several:
            return (nil, Doubt(text: "More than one card fits this notification. Open the Feed to answer the one you mean."))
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
        let list = store.showsBuckets ? store.buckets.flatMap { $0.threads.map(\.head) } : store.visible
        // A notification's page has no place in the Feed's lists until its card is known.
        let index = pinned == nil ? nil : list.firstIndex { $0.asking == entry?.asking }
        Group {
            if let entry {
                ScrollView {
                    article(entry)
                }
                .scrollDismissesKeyboard(.interactively)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .id(entry.id)
                // On a wide window the card takes the width the owner chose for Chat and Gram
                // (one width for all three), and its edges drag the same way.
                .conversationColumnResizer(.feed)
                .safeAreaInset(edge: .bottom) {
                    if let doubt {
                        doubtBar(doubt)
                    } else if entry.asking == pinned, entry.isPending() {
                        // Never so tall that the card is crowded out (keyboard up, landscape):
                        // past this the bar's stacked buttons give up height and scroll.
                        HeightCap(cap: readerHeight > 0 ? readerHeight * 0.6 : .infinity) { answerBar(entry) }
                    } else if pinned != nil, store.takesDiscussion(entry) {
                        // Never hidden on a card that takes no answer: follow up on any of them.
                        FeedDiscussBar(entry: entry, box: draft(entry)).id(entry.asking)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .conversationColumn(cap: Self.compactWidth)
                            .background(Palette.ground)
                            .overlay(alignment: .top) { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
                    }
                }
                // Measured outside the inset: inside, the bar's own height would feed back into it.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { readerHeight = $0 }
                .modifier(ChatTextScaled())
            } else if let doubt {
                VStack(spacing: 14) {
                    if doubt.checking { ProgressView() }
                    Text(doubt.text)
                        .font(Typography.app(15))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                    toFeed
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !store.loaded {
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
        #if targetEnvironment(macCatalyst)
        // The system's bar took the Mac over 100 ms to set up, more than the rest of the page.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 0) {
                starButton(entry).background(Palette.surfaceRaised, in: Circle())
                Spacer()
                HStack(spacing: 0) { stepButtons(list, index) }.background(Palette.surfaceRaised, in: Capsule())
                Spacer()
                shareButton(entry).background(Palette.surfaceRaised, in: Circle())
            }
            .buttonStyle(FeedBarButton())
            .padding(.horizontal, 10)
            .frame(height: 56)
            .background(Palette.ground)
        }
        #else
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                starButton(entry)
                Spacer()
                stepButtons(list, index)
                Spacer()
                shareButton(entry)
            }
        }
        #endif
        .modifier(FeedAnswerPrompts(shown: !rehearsal))
        // On the page, not on the Feed's stack: in the split layout what is attached to the
        // stack does not present while a card is pushed.
        .fullScreenCover(item: $asking) { FeedAgentPage(target: $0) }
        .onAppear {
            if rehearsal { return }
            onScreen = true
            if let entry, doubt == nil { store.setRead([entry], true) }
        }
        .onDisappear { onScreen = false }
        // The card's replies are seen while the page is in front of the owner, those that
        // arrive meanwhile too; one that comes in the background stays new until they return.
        .onChange(of: onScreen && scenePhase == .active && doubt == nil ? entry.map(store.newReplies) : nil, initial: true) { _, new in
            if let entry, (new ?? 0) > 0 { store.seeReplies(entry) }
        }
        // A notification's card is known: the page is that card's from now on.
        .onChange(of: pinned == nil ? link.flatMap { store.linked($0) }?.asking : nil, initial: true) { _, found in
            guard let found, let entry = store.entry(found) else { return }
            pinned = found
            store.setRead([entry], true)
        }
        .onChange(of: pinned.flatMap { store.entry($0) }, initial: true) { _, listed in
            if let listed {
                last = listed
            } else if let request = last?.request,
                      let taken = store.entries.first(where: { $0.machine == last?.machine && $0.from == request.reference }) {
                // The request the page shows was taken on: the page goes on to its card, with
                // the follow-up being written.
                let written = last.flatMap { drafts.boxes[DraftKey(asking: $0.asking, shown: $0.shown)] }
                if let written, !written.message.trimmed.isEmpty || !written.draft.images.images.isEmpty {
                    drafts.boxes[DraftKey(asking: taken.asking, shown: taken.shown)] = written
                    discussing = true
                }
                pinned = taken.asking
            }
        }
        // Images that went with an answer are off its draft, whether or not the reader stays.
        .onChange(of: store.deliveredImages) { _, delivered in
            for box in drafts.boxes.values where box.draft.answerImages.images.contains(where: { delivered.contains($0.id) }) {
                box.draft.answerImages.images.removeAll { delivered.contains($0.id) }
            }
        }
        .onChange(of: store.answered) { _, answered in
            guard !rehearsal, let answered, answered.asking == pinned else { return }
            store.answered = nil
            // The reply went: it is not offered again if the card comes back.
            for (key, box) in drafts.boxes where key.asking == answered.asking { box.answer.text = "" }
            if let next = answered.next.flatMap({ store.entry($0) }) {
                show(next)
            } else {
                dismiss()
            }
        }
    }

    @ViewBuilder private func starButton(_ entry: FeedEntry?) -> some View {
        if let entry {
            Button { store.toggleStar(entry) } label: {
                Image(systemName: store.isStarred(entry) ? "star.fill" : "star")
            }
            .accessibilityLabel(store.isStarred(entry) ? "Unstar" : "Star")
        }
    }

    /// The cards before and after this one.
    @ViewBuilder private func stepButtons(_ list: [FeedEntry], _ index: Int?) -> some View {
        Button { move(list, index, -1) } label: { Image(systemName: "chevron.up") }
            .disabled(index.map { $0 == 0 } ?? true)
            .accessibilityLabel("Previous")
        Button { move(list, index, 1) } label: { Image(systemName: "chevron.down") }
            .disabled(index.map { $0 == list.count - 1 } ?? true)
            .accessibilityLabel("Next")
    }

    @ViewBuilder private func shareButton(_ entry: FeedEntry?) -> some View {
        if let link = entry?.link {
            ShareLink(item: link)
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
            toFeed
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Palette.ground)
    }

    private func article(_ entry: FeedEntry) -> some View {
        // Lazy, down to each paragraph and each line of the history: every text here can be
        // selected, which costs UIKit some milliseconds apiece to set up and again to take down.
        LazyVStack(alignment: .leading, spacing: 0) {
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
            .selectableAtRest()
            .padding(.top, 6)
            let thread = store.thread(entry)
            if let thread {
                HStack(spacing: 6) {
                    FeedChip(text: thread.bucket.title, tint: Self.tint(thread.bucket))
                    FeedPriorityBadge(priority: thread.priority)
                    if thread.round > 1 { FeedChip(text: "第\(thread.round)轮") }
                }
                .padding(.top, 8)
                .accessibilityIdentifier("feed-reader-chips")
            }
            if let date = entry.date {
                Text(verbatim: date.formatted(.dateTime.year().month().day().hour().minute().timeZone(.specificName(.short))))
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .padding(.top, 4)
            }
            // The work as it stands, on the live card only: a kept answer's block is history.
            if !entry.isKept, let work = entry.work {
                FeedWorkPanel(work: work, priority: thread?.priority)
                    .padding(.top, 14)
            }
            if !entry.body.isEmpty {
                ChatMarkdownRows(markdown: entry.body, tone: .article, top: 18)
            }
            // A request's images are served under its token.
            FeedImagesRow(entry: entry, height: 180, opensFullSize: true, token: entry.request?.request)
                .padding(.top, 18)
            FeedStatusLine(entry: entry, output: store.outputs[entry.asking], lines: nil)
                .padding(.top, 18)
            if let thread {
                FeedHistorySection(thread: thread, messages: store.messages(thread), awaiting: store.awaiting)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 32)
        .conversationColumn(cap: Self.compactWidth, probe: "feed-column")
    }

    static func tint(_ bucket: FeedBucket) -> Color {
        switch bucket {
        case .needsYou: return Palette.waiting
        case .blocked: return Palette.died
        case .moving: return Palette.brand
        case .settled: return Palette.textDim
        }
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

    /// Under a card that waits for the owner: decide it (`FeedDecideBar`), or discuss it.
    private func answerBar(_ entry: FeedEntry) -> some View {
        let discusses = store.takesDiscussion(entry)
        // Asking the agent about the card happens in the card where its herdr keeps messages;
        // elsewhere the agent's own page opens over it.
        let ask: (() -> Void)? = discusses ? { discussing = true } : FeedAskTarget(entry).map { target in
            return { asking = target }
        }
        return VStack(alignment: .leading, spacing: 10) {
            if discusses {
                // Two things the owner can do with an open card, never confused: decide it, or
                // talk about it without deciding.
                Picker("", selection: $discussing) {
                    Text("决定 · Decide").tag(false)
                    Text("讨论 · Discuss").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("feed-mode")
            }
            if discussing && discusses {
                FeedDiscussBar(entry: entry, box: draft(entry)).id(entry.asking)
            } else {
                FeedDecideBar(entry: entry, box: draft(entry), ask: ask, startsTyping: $startsTyping).id(entry.asking)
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
        last = nil
        discussing = false
        store.setRead([next], true)
    }
}

/// The reading size the owner set for Chat applies to a card too. Read here and not by the
/// page: any write to the app's defaults redraws the view that holds an `@AppStorage`.
private struct ChatTextScaled: ViewModifier {
    @AppStorage(ChatTextSize.storageKey) private var fontSize = ChatTextSize.defaultPoints

    func body(content: Content) -> some View {
        content.environment(\.chatTextScale, CGFloat(fontSize / ChatTextSize.defaultPoints))
    }
}

/// The decide bar's text field over the card's buttons, a view of its own: what is written is
/// observed by its field and Send alone (`FeedDraftBox`). Send answers with
/// the text alone, whatever buttons the card has: the owner is never made to pick a choice
/// they do not want in order to say something else. A button sends the text along with it.
private struct FeedDecideBar: View {
    let entry: FeedEntry
    @ObservedObject var box: FeedDraftBox
    let ask: (() -> Void)?
    @Binding var startsTyping: Bool
    @ObservedObject private var store = FeedStore.shared
    @FocusState private var typing: Bool

    var body: some View {
        let images = box.draft.answerImages
        // Nothing is answered while an image is still loading.
        let sending = store.sending.contains(entry.asking) || !images.ready
        FeedAttachmentStrip(images: $box.draft.answerImages.images)
        HStack(alignment: .bottom, spacing: 8) {
            // Images go with an answer where the card's herdr keeps the owner's messages.
            if store.takesDiscussion(entry) { FeedAttachButton(attached: $box.draft.answerImages) }
            FeedDraftField(placeholder: entry.replyPlaceholder ?? "Reply", draft: box.answer, typing: $typing,
                           identifier: "feed-reply-field")
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            FeedSendButton(draft: box.answer, icon: "arrow.up", iconSize: 16, tint: Palette.text, disabled: sending) {
                typing = false
                store.choose(entry, nil, text: box.answer.trimmed, images: images.images)
            }
            .accessibilityLabel("Send")
        }
        .task {
            guard startsTyping else { return }
            // A field takes no focus while its page is still being pushed.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            startsTyping = false
            typing = true
        }
        // The row also shows for a card with no buttons when there is an agent to ask.
        if !entry.actions.isEmpty || ask != nil {
            FeedActionButtons(entry: entry, sending: sending, onChoose: { action in
                typing = false
                let note = box.answer.trimmed
                store.choose(entry, action, text: note.isEmpty ? nil : note, images: images.images)
            }, onAsk: ask.map { ask in { typing = false; ask() } }, stackCap: 220)
        } else if sending {
            ProgressView().controlSize(.small).tint(Palette.textDim)
        }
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

/// The Board's row on the card's page: state, who or what it waits on and since when (or
/// until), the last verified progress, what is next, the ETA and the agent.
private struct FeedWorkPanel: View {
    let work: FeedWork
    let priority: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    FeedChip(text: work.state == .moving ? "进行中" : work.state == .blocked ? "卡住" : "完成",
                             tint: work.state == .moving ? Palette.brand : work.state == .blocked ? Palette.died : Palette.done)
                    FeedPriorityBadge(priority: priority)
                }
                if let until = work.until {
                    field("等到", feedClock(until))
                } else if let on = work.blockedOn, work.state == .blocked {
                    field("卡在", on + (work.blockedSince.map { " · " + FeedTime.span(context.date.timeIntervalSince($0)) } ?? ""))
                }
                if let progress = work.progress {
                    field("进展", progress + (work.progressAt.map { " · " + feedClock($0) } ?? ""))
                }
                if let next = work.next { field("下一步", next) }
                if let eta = work.eta { field("ETA", eta) }
                if let agent = work.agent { field("Agent", agent) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .accessibilityIdentifier("feed-work-panel")
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(Typography.app(13, .semibold))
                .foregroundStyle(Palette.textFaint)
                .frame(width: 52, alignment: .leading)
            Text(verbatim: value)
                .font(Typography.app(14))
                .foregroundStyle(Palette.text)
                .selectableAtRest()
        }
    }
}

/// "历史与进展": the card's whole life, oldest first, with each round under its header and
/// the owner's messages and their replies in line. Collapsed on a card still in play (bar
/// its newest few lines), open on a settled one or one with a discussion.
private struct FeedHistorySection: View {
    let thread: FeedThread
    let messages: [FeedMessage]
    let awaiting: FeedAwaiting
    @State private var expanded: Bool

    init(thread: FeedThread, messages: [FeedMessage], awaiting: FeedAwaiting) {
        self.thread = thread
        self.messages = messages
        self.awaiting = awaiting
        _expanded = State(initialValue: thread.bucket == .settled || !messages.isEmpty)
    }

    var body: some View {
        let events = thread.timeline(messages: messages)
        if !events.isEmpty {
            // Rows of the page's own lazy stack, not a stack of their own.
            Group {
                Button { withAnimation { expanded.toggle() } } label: {
                    HStack {
                        Text(verbatim: "历史与进展 · \(events.count)")
                            .font(Typography.app(15, .semibold))
                            .foregroundStyle(Palette.text)
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .foregroundStyle(Palette.textDim)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feed-history")
                .padding(.top, 22)
                ForEach(expanded ? events : Array(events.suffix(3))) { event in
                    VStack(alignment: .leading, spacing: 10) {
                        if event.kind == .asked, thread.round > 1, let round = event.round {
                            Text(verbatim: "第\(round)轮 · " + (event.at.map(feedClock) ?? "") + " — " + event.text)
                                .font(Typography.app(13, .bold))
                                .foregroundStyle(Palette.textDim)
                                .selectableAtRest()
                                .padding(.top, 4)
                        }
                        FeedEventRow(event: event, card: thread.head,
                                     waiting: !event.answered && event.message.map { awaiting.waits($0.message) } == true)
                    }
                    .padding(.top, 10)
                }
            }
        }
    }
}

private struct FeedEventRow: View {
    let event: FeedEvent
    let card: FeedEntry
    /// A message sent from here whose reply is still being read for (`FeedAwaiting`).
    var waiting = false
    @State private var whole = false

    var body: some View {
        let mine = event.kind == .message
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 18)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: [event.at.map(feedClock), event.by].compactMap { $0 }.joined(separator: " · "))
                        .font(Typography.app(12))
                        .foregroundStyle(Palette.textFaint)
                    Text(verbatim: event.text)
                        .font(Typography.app(15))
                        .foregroundStyle(Palette.text)
                        .lineLimit(whole ? nil : 3)
                        .selectableAtRest()
                        .onTapGesture { whole.toggle() }
                    if event.message != nil {
                        HStack(spacing: 6) {
                            if waiting { ProgressView().controlSize(.small) }
                            Text(verbatim: event.answered ? "已回复" : waiting ? "已送达 · 回复中…" : "已送达 · 等 agent 回复")
                                .font(Typography.app(12))
                                .foregroundStyle(event.answered ? Palette.done : Palette.textFaint)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("feed-event")
            // Apart from the line read as one: each image opens on its own.
            if let images = event.images, !images.isEmpty {
                FeedImagesRow(entry: card, height: 64, opensFullSize: true, owned: images, token: event.imageToken,
                              message: event.message)
                    .padding(.leading, 26)
            }
        }
        .padding(mine ? 8 : 0)
        .background(mine ? Palette.brand.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var icon: String {
        switch event.kind {
        case .asked: return "questionmark.circle"
        case .answered: return "arrowshape.turn.up.left.fill"
        case .receipt(let done): return done ? "checkmark.circle.fill" : "xmark.octagon.fill"
        case .message: return "person.fill"
        case .reply: return "bubble.left.fill"
        case .step(let kind):
            switch kind {
            case "merged": return "arrow.triangle.merge"
            case "deployed": return "shippingbox"
            case "validated": return "checkmark.seal"
            case "failed": return "xmark.octagon"
            case "blocked": return "hand.raised"
            case "progress", "moving": return "arrow.forward.circle"
            case "reopened": return "arrow.uturn.backward.circle"
            case "closed": return "flag.checkered"
            default: return "circle.fill"
            }
        }
    }

    private var tint: Color {
        switch event.kind {
        case .message, .reply: return Palette.brand
        case .receipt(let done): return done ? Palette.done : Palette.died
        case .answered: return Palette.text
        default: return Palette.textDim
        }
    }
}
