import HerdrKit
import SwiftUI

/// The board's state, shared by its tab on every layout: the tasks a script on one of the
/// owner's machines ranks (`board/fleet.json` there), and the order the owner wants them in,
/// written back beside it (`fleet.order.json`). The machine is the source of truth for both,
/// so every device shows the same; this device's copy is what shows until the machine answers.
@MainActor
final class BoardStore: ObservableObject {
    static let shared = BoardStore()

    @Published private(set) var board: Board?
    @Published private(set) var order = BoardOrder()
    /// The saved machine the board came from (`SavedHost.id.uuidString`): asked alone from
    /// then on, and where the owner's order goes.
    @Published private(set) var machine: String?
    /// Why the board on screen may be out of date, or why none was found.
    @Published private(set) var problems: [String] = []
    @Published private(set) var loaded = false
    @Published var failure: String?

    private var loading = false
    private var again = false
    /// Bumped by a change made here, so a board read before it can't put the old order back.
    private var generation = 0
    /// The order the machine has yet to take: the last one the owner made.
    private var pending: BoardOrder?
    private var sending = false

    /// What the machine printed last, kept between launches so the tab is full at once.
    private struct Cached: Codable {
        var machine: String
        var files: Data
    }
    private static let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("board-cache.json")

    private init() {
        if let data = try? Data(contentsOf: Self.cacheURL),
           let cached = try? JSONDecoder().decode(Cached.self, from: data),
           let files = try? BoardFiles.parse(cached.files) {
            (board, order, machine) = (files.board, files.order, cached.machine)
        }
    }

    var machineLabel: String? {
        SavedHostsStore.shared.hosts.first { $0.id.uuidString == machine }?.label
    }

    /// The open tasks as the owner sees them, top first.
    var open: [BoardItem] { board?.open(order: order) ?? [] }

    /// Reads the board: from the machine that served it last, or, until one has, from every
    /// machine the Feed reads, where the board generated last shows. Asked for while a read
    /// is under way, it reads once more after it, so what a change made meanwhile left on
    /// the machine is what shows in the end.
    // ponytail: one board. Should several machines publish one, the others never show.
    func load() async {
        guard !loading else { again = true; return }
        loading = true
        defer { loading = false; loaded = true }
        repeat {
            again = false
            let saved = SavedHostsStore.shared.hosts
            if let host = saved.first(where: { $0.id.uuidString == machine }) {
                if await read([host]) { continue }
                // That machine keeps no board any more: look for one elsewhere.
                forget()
            } else if machine != nil {
                // Its machine was removed from this device: its board goes with it.
                forget()
            }
            let picked = UserDefaults.standard.string(forKey: FeedPreference.machineKey) ?? ""
            _ = await read(saved.contains { $0.id.uuidString == picked } ? saved.filter { $0.id.uuidString == picked } : saved)
        } while again
    }

    /// Drops the board on screen and this device's copy of it.
    private func forget() {
        (board, order, machine) = (nil, BoardOrder(), nil)
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }

    /// Asks `hosts` for their board and shows the one generated last. False when they were
    /// asked and every one that answered has none.
    private func read(_ hosts: [SavedHost]) async -> Bool {
        let started = generation
        var newest: (machine: String, files: Data, board: Board, order: BoardOrder)?
        var unreadable = false
        var failed: [String] = []
        var asked = 0
        await withTaskGroup(of: (SavedHost, Result<Data?, Error>).self) { group in
            for host in hosts {
                // A machine saved without its secret on this phone has no board to read here.
                guard let client = FleetClients.shared.client(for: host) else { continue }
                asked += 1
                group.addTask {
                    do { return (host, .success(try await client.boardFiles())) } catch { return (host, .failure(error)) }
                }
            }
            for await (host, result) in group {
                switch result {
                case .success(let files?):
                    // A board read while its script writes it is not one: the one on screen
                    // stays, and the next read is a minute away.
                    guard let read = try? BoardFiles.parse(files) else { unreadable = true; continue }
                    if newest.map({ read.board.generatedAt > $0.board.generatedAt }) ?? true {
                        newest = (host.id.uuidString, files, read.board, read.order)
                    }
                case .success(nil):
                    break
                case .failure(let error):
                    let why = (error as? TransportError)?.description ?? error.localizedDescription
                    failed.append("\(host.label): couldn't be reached (\(why))")
                }
            }
        }
        // A machine that cannot be asked is news only while no other shows a board: the one
        // that served the board on screen, or all there is to say on an empty tab.
        problems = newest == nil ? failed.sorted() : []
        // "It has none" is an answer: a machine that could not be asked has not given it.
        guard let newest else { return unreadable || !failed.isEmpty || asked == 0 }
        // A change made here since the read started, or one still on its way to the machine,
        // is newer than what was read: the read after the send shows it.
        guard generation == started, !sending, pending == nil else { return true }
        // A machine removed from this device while it was being read shows nothing here.
        guard SavedHostsStore.shared.hosts.contains(where: { $0.id.uuidString == newest.machine }) else { return true }
        (board, order, machine) = (newest.board, newest.order, newest.machine)
        if let data = try? JSONEncoder().encode(Cached(machine: newest.machine, files: newest.files)) {
            try? data.write(to: Self.cacheURL, options: .atomic)
        }
        return true
    }

    /// The owner dragged the open tasks into the order `ids`.
    // ponytail: the order is one value and the last drag is it. A drag on a device that has
    // not yet shown another device's drag (up to a minute, the poll) replaces that one.
    // Moves as operations ("this before that") if two devices ever reorder at once.
    func reorder(_ ids: [String]) {
        guard let board else { return }
        order.order = ids
        // Newer than the board it was made on, whatever this device's clock says.
        order.orderAt = max(Date(), board.generatedAt.addingTimeInterval(1))
        generation += 1
        pending = order
        Task { await send() }
    }

    /// Writes the order to the board's machine, whole: the file is the order and nothing else,
    /// so nothing is read first and the later write is the owner's later wish.
    private func send() async {
        guard !sending else { return }
        sending = true
        while let order = pending {
            pending = nil
            do {
                guard let client = FleetClients.shared.client(forMachine: machine) else {
                    throw TransportError.machineCommandFailed(stderr: "The machine the board came from is no longer saved here.")
                }
                try await client.writeBoardOrder(BoardFiles.encode(order))
                generation += 1
            } catch {
                // Back to what the machine has: an order that did not arrive must not show.
                pending = nil
                failure = (error as? TransportError)?.description ?? error.localizedDescription
            }
        }
        // Released before the read, with no suspension since nothing was found pending: a
        // drag made while it runs starts its own send.
        sending = false
        await load()
    }
}

/// The Board tab: the tasks the orchestrator ranks for the owner, each with its state, what
/// it waits on and for how long, its next step and when it is due. The owner drags them into
/// the order they want, which goes back to the machine the board came from. Finished tasks
/// sit below, faded.
struct BoardView: View {
    @ObservedObject private var store = BoardStore.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .background(Palette.ground)
        // A minute's poll while the tab shows, as the Feed's.
        .task {
            while !Task.isCancelled {
                await store.load()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await store.load() }
        }
        .alert("Couldn't send", isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: store.failure ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Board")
                .font(Typography.app(28, .bold))
                .foregroundStyle(Palette.text)
            Spacer(minLength: 8)
            if let board = store.board {
                // Counted live, so a board its script stopped publishing shows its age.
                TimelineView(.everyMinute) { context in
                    let age = context.date.timeIntervalSince(board.generatedAt)
                    Text(verbatim: [store.machineLabel, "updated \(BoardTime.span(age)) ago"].compactMap { $0 }.joined(separator: " · "))
                        .font(Typography.app(12))
                        .foregroundStyle(age > 3600 ? Palette.waiting : Palette.textFaint)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
        .frame(minHeight: 54)
    }

    @ViewBuilder
    private var content: some View {
        if let board = store.board {
            tasks(board)
        } else if !store.loaded {
            Spacer(); ProgressView().tint(Palette.textDim); Spacer()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("No board yet")
                        .font(Typography.app(20, .semibold))
                        .foregroundStyle(Palette.text)
                    Text("Your orchestrator publishes the tasks it ranks for you to a file on one of your machines. They show here with what each waits on and for how long, and you drag them into the order you want.")
                        .font(Typography.app(15))
                        .foregroundStyle(Palette.textDim)
                    CopyableCommand(command: "~/.config/herdr/board/fleet.json")
                    ForEach(store.problems, id: \.self, content: problem)
                }
                .padding(20)
            }
            .refreshable { await store.load() }
        }
    }

    private func tasks(_ board: Board) -> some View {
        let open = store.open
        let longest = board.blockedLongest
        // Captions are rows, not section headers: a plain list's pinned headers bring the
        // system's scroll edge effect, which on a Mac blurs the rows under it (see FeedView).
        return List {
            if board.waits(for: store.order) {
                caption("Your order is sent. The orchestrator takes it at its next update.")
                    .accessibilityIdentifier("board-order-waits")
            }
            ForEach(Array(open.enumerated()), id: \.element.id) { index, item in
                row(item, place: index + 1, longest: item.id == longest)
                    .contextMenu {
                        if index > 0 {
                            Button { store.reorder([item.id] + open.map(\.id).filter { $0 != item.id }) } label: {
                                Label("Move to top", systemImage: "arrow.up.to.line")
                            }
                        }
                    }
            }
            .onMove { from, to in
                var ids = open.map(\.id)
                ids.move(fromOffsets: from, toOffset: to)
                store.reorder(ids)
            }
            if !open.isEmpty { caption("Drag a task to where you want it.") }
            let done = board.done
            if !done.isEmpty {
                caption("Done")
                ForEach(done) { item in
                    row(item, place: nil, longest: false).opacity(0.45)
                }
            }
            ForEach(store.problems, id: \.self) { why in
                problem(why).listRowBackground(Palette.ground).listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // The handles show all the time: the order is what the tab is for.
        .environment(\.editMode, .constant(.active))
        .refreshable { await store.load() }
    }

    private func row(_ item: BoardItem, place: Int?, longest: Bool) -> some View {
        BoardRow(item: item, place: place, longest: longest)
            .listRowBackground(Palette.ground)
            .listRowSeparatorTint(Palette.hairlineQuiet)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
            .accessibilityIdentifier("board-task-\(item.id)")
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Typography.app(13, .semibold))
            .foregroundStyle(Palette.textFaint)
            .listRowBackground(Palette.ground)
            .listRowSeparator(.hidden)
    }

    private func problem(_ why: String) -> some View {
        Label {
            Text(verbatim: why)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(Typography.app(13))
        .foregroundStyle(Palette.textFaint)
    }
}

/// One task: its place and title, its state (for a blocked one, for how long, counted live),
/// what it waits on, its next step and when it is due.
private struct BoardRow: View {
    let item: BoardItem
    /// Its place among the open tasks; nil for a finished one.
    let place: Int?
    let longest: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: place.map(String.init) ?? "✓")
                .font(Typography.machine(15, .semibold))
                .foregroundStyle(Palette.textFaint)
                .frame(minWidth: 18, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: item.title)
                    .font(Typography.app(17, .semibold))
                    .foregroundStyle(Palette.text)
                TimelineView(.everyMinute) { context in state(at: context.date) }
                if item.state == .blocked, let on = item.blockedOn {
                    Text(verbatim: on)
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.text)
                }
                if item.state != .done {
                    if let next = item.next { line("Next", next) }
                    if let eta = item.eta { line("ETA", eta) }
                }
            }
        }
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// The state as a chip. A blocked task says for how long: amber, red from a day on, and
    /// filled on the one blocked longest, so that one is found at a glance.
    private func state(at now: Date) -> some View {
        let text: String
        let tint: Color
        switch item.state {
        case .blocked:
            let blocked = item.blockedFor(at: now)
            text = (["Blocked", blocked.map(BoardTime.span)].compactMap { $0 }.joined(separator: " ")
                + (longest ? " · longest" : ""))
            tint = (blocked ?? 0) >= 86_400 ? Palette.died : Palette.waiting
        case .moving:
            (text, tint) = ("Moving", Palette.working)
        case .done:
            text = ["Done", item.endedAt.map { GramDates.rowTime(for: $0, now: now) }].compactMap { $0 }.joined(separator: " · ")
            tint = Palette.done
        }
        return Text(verbatim: text.uppercased())
            .font(Typography.app(12, .semibold))
            .kerning(0.3)
            .foregroundStyle(longest ? Palette.ground : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(longest ? tint : tint.opacity(0.14)))
    }

    private func line(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(Typography.app(13, .semibold))
                .foregroundStyle(Palette.textFaint)
                .frame(width: 34, alignment: .leading)
            Text(verbatim: text)
                .font(Typography.app(13))
                .foregroundStyle(Palette.textDim)
        }
    }
}
