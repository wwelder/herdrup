import HerdrKit
import SwiftUI

/// The board's state, shared by its tab on every layout: the tasks a script on one of the
/// owner's machines ranks (`board/fleet.json` there), and what the owner wants of them,
/// written back beside it: their order (`fleet.order.json`) and a note on any (a file each in
/// `fleet.notes/`). The machine is the source of truth for all of it, so every device shows
/// the same; this device's copy is what shows until the machine answers.
@MainActor
final class BoardStore: ObservableObject {
    static let shared = BoardStore()

    @Published private(set) var board: Board?
    @Published private(set) var order = BoardOrder()
    /// The saved machine the board came from (`SavedHost.id.uuidString`): asked alone from
    /// then on, and where the owner's order and notes go.
    @Published private(set) var machine: String?
    /// Why the board on screen may be out of date, or why none was found.
    @Published private(set) var problems: [String] = []
    @Published private(set) var loaded = false
    @Published var failure: String?

    private var loading = false
    private var again = false
    /// Bumped by a change made here, so a board read before it can't put the old order back.
    private var generation = 0
    /// One wish of the owner's, as the one file it is on the machine.
    private enum Edit {
        case order(BoardOrder)
        case note(id: String, BoardOrder.Note?)
    }
    /// Changes the machine has yet to take, in the order the owner made them.
    private var edits: [Edit] = []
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
        guard generation == started, !sending, edits.isEmpty else { return true }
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
        change(.order(order))
    }

    /// The owner's note on a task; an empty one takes it away.
    func setNote(_ text: String, for id: String) {
        // ponytail: a longer note is cut without a word. A counter in the alert if he ever
        // writes that much.
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(BoardOrder.Note.maxLength))
        guard text != order.notes[id]?.text ?? "" else { return }
        let note = text.isEmpty ? nil : BoardOrder.Note(text: text, at: Date())
        order.notes[id] = note
        change(.note(id: id, note))
    }

    /// Sends a change already made on screen to the board's machine.
    private func change(_ edit: Edit) {
        generation += 1
        edits.append(edit)
        Task { await send() }
    }

    /// Writes each change as its own file on the machine, in the order the owner made them.
    /// No write reads first or holds anything another device wrote: the order is one file,
    /// a note is one file per task, and the later write of either is the owner's later wish.
    private func send() async {
        guard !sending else { return }
        sending = true
        while !edits.isEmpty {
            let edit = edits.removeFirst()
            do {
                guard let client = FleetClients.shared.client(forMachine: machine) else {
                    throw TransportError.machineCommandFailed(stderr: "The machine the board came from is no longer saved here.")
                }
                switch edit {
                case .order(let order):
                    try await client.writeBoardOrder(BoardFiles.encode(order))
                case .note(let id, let note):
                    try await client.writeBoardNote(note.map { BoardFiles.encode(note: $0, for: id) },
                                                    named: BoardFiles.noteName(for: id))
                }
                generation += 1
            } catch {
                // Back to what the machine has: a change that did not arrive must not show.
                edits = []
                failure = (error as? TransportError)?.description ?? error.localizedDescription
            }
        }
        // Released before the read, with no suspension since the queue was found empty: a
        // change made while it runs starts its own send.
        sending = false
        await load()
    }
}

/// The Board tab: the tasks the orchestrator ranks for the owner, each with its state, what
/// it waits on and for how long, its next step and when it is due. The owner drags them into
/// the order they want and leaves a note on any; both go back to the machine the board came
/// from. Finished tasks sit below, faded.
struct BoardView: View {
    @ObservedObject private var store = BoardStore.shared
    /// The task whose note is being written.
    @State private var noting: BoardItem?
    @State private var note = ""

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
        .alert("What you want here", isPresented: Binding(get: { noting != nil }, set: { if !$0 { noting = nil } }),
               presenting: noting) { item in
            TextField("A note for the orchestrator", text: $note)
            Button("Save") { store.setNote(note, for: item.id) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(verbatim: item.title)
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
                        Button { edit(item) } label: { Label("Note", systemImage: "square.and.pencil") }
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
            if !open.isEmpty { caption("Drag a task to where you want it. Tap one to leave a note.") }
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
        BoardRow(item: item, place: place, longest: longest, note: store.order.notes[item.id]?.text)
            .contentShape(Rectangle())
            .onTapGesture { edit(item) }
            .listRowBackground(Palette.ground)
            .listRowSeparatorTint(Palette.hairlineQuiet)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
            .accessibilityIdentifier("board-task-\(item.id)")
    }

    private func edit(_ item: BoardItem) {
        note = store.order.notes[item.id]?.text ?? ""
        noting = item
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
/// what it waits on, its next step and when it is due, and the owner's note.
private struct BoardRow: View {
    let item: BoardItem
    /// Its place among the open tasks; nil for a finished one.
    let place: Int?
    let longest: Bool
    let note: String?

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
                if let note {
                    // Not a Label: the list would start the row's separator at its text.
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "square.and.pencil")
                            .frame(width: 34, alignment: .leading)
                        Text(verbatim: note)
                    }
                    .font(Typography.app(13, .medium))
                    .foregroundStyle(Palette.brand)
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
