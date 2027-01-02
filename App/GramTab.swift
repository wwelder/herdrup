import HerdrKit
import SwiftUI

/// Connections to saved machines that do not depend on which machine is open in Agents. Gram
/// talks to the orchestrator's machine over one, and the Feed reads every machine over them.
/// A connection is made on first use and again after a drop (`CitadelTransport` does both).
// ponytail: one SSH connection per saved machine, and a second one to the machine that is open
// in Agents. Share the home's transport for that machine if the extra connection ever matters.
// A machine whose key is replaced in place keeps its old connection until the app restarts.
@MainActor
final class FleetClients {
    static let shared = FleetClients()

    private var live: [UUID: (host: SavedHost, client: HerdrClient)] = [:]
    /// The session that served a machine's feed last, when that was not its default one,
    /// with the client it was made from: a machine edited in place gets a new client, and a
    /// pick made for the old one must not be used with it.
    private var feedMoved: [UUID: (from: HerdrClient, to: HerdrClient)] = [:]
    /// What keeps a machine's last listing, with the client it was read over (as `feedMoved`).
    private var feedReaders: [UUID: (from: HerdrClient, reader: FeedReader)] = [:]

    /// A client for the machine's default herdr session, or nil when this phone holds no key
    /// or password for it.
    func client(for host: SavedHost) -> HerdrClient? {
        #if DEBUG
        // A mock run (UI tests, screenshots) must not dial the machines saved on the device.
        if ScreenshotMock.mode != nil { return nil }
        #endif
        if let held = live[host.id], held.host == host { return held.client }
        guard let credentials = SavedHostsStore.shared.credentials(for: host) else { return nil }
        let transport = CitadelTransport(credentials: credentials, hostKeyPolicy: KeychainHostKeyPolicy.shared)
        let client = HerdrClient(transport: transport, contentCache: AppContentCache.scope(for: credentials))
        live[host.id] = (host, client)
        return client
    }

    /// Reads the machine's feed. The feed is the machine's, not a session's (herdr keeps one
    /// `feeds` folder), so while the default session is stopped a running one serves it.
    /// The default session is asked first every time, so it serves again once it is back.
    /// Nil is what `feedList` gives: a herdr without feeds, or no key for the machine here.
    // ponytail: a machine whose default session stays stopped costs one refused request and
    // one `session list` a listing. Remember the pick across listings if that ever matters.
    func feedList(for host: SavedHost) async throws -> HerdrClient.FeedListing? {
        guard let client = client(for: host) else { return nil }
        let reader = feedReaders[host.id].flatMap { $0.from === client ? $0.reader : nil } ?? FeedReader()
        feedReaders[host.id] = (client, reader)
        do {
            let cards = try await reader.read(client)
            feedMoved[host.id] = nil
            return cards
        } catch TransportError.daemonUnavailable {
            // The pick in use stays until this listing knows what replaces it, so an answer
            // or a mark sent meanwhile still goes to a session that runs.
            let sessions: [HerdrSession]
            do {
                sessions = try await client.listSessions()
            } catch TransportError.machineCommandFailed {
                // A herdr from before sessions: the default one is all there is.
                sessions = []
            }
            guard let running = HerdrSession.anyRunning(sessions) else {
                feedMoved[host.id] = nil
                throw TransportError.daemonUnavailable(host: host.label)
            }
            // The default one came up meanwhile, or the machine cannot address another.
            guard !running.default, let other = client.forSession(running.name) else {
                let cards = try await reader.read(client)
                feedMoved[host.id] = nil
                return cards
            }
            let cards = try await reader.read(other)
            // The machine may have been edited while this was out: the pick belongs to the
            // client it was made from.
            if live[host.id]?.client === client { feedMoved[host.id] = (client, other) }
            return cards
        }
    }

    /// A client for what belongs to a machine's feed rather than to one session (read marks
    /// and answers): the session that served the feed last. An agent's question is no
    /// exception: herdr delivers its answer with `herdr --session <asker's> agent prompt`,
    /// whichever session received it.
    func feedClient(for host: SavedHost) -> HerdrClient? {
        guard let client = client(for: host) else { return nil }
        if let moved = feedMoved[host.id], moved.from === client { return moved.to }
        return client
    }

    /// The same, by the id a feed card carries (`FeedEntry.machine`).
    func client(forMachine id: String?) -> HerdrClient? {
        guard let id, let host = SavedHostsStore.shared.hosts.first(where: { $0.id.uuidString == id }) else { return nil }
        return client(for: host)
    }

    /// `feedClient(for:)` by the id a feed card carries.
    func feedClient(forMachine id: String?) -> HerdrClient? {
        guard let id, let host = SavedHostsStore.shared.hosts.first(where: { $0.id.uuidString == id }) else { return nil }
        return feedClient(for: host)
    }
}

extension SavedHost {
    /// What a connection to the machine is made from. A machine edited in place keeps its id,
    /// not this, so what Gram found over the old connection is not kept for the new one.
    var connectionKey: String { [id.uuidString, host, username, auth.rawValue, account].joined(separator: "|") }
}

/// Where Gram finds the orchestrator: a saved machine and the agent's herdr name there.
enum OrchestratorPreference {
    /// `SavedHost.id.uuidString`; "" until the owner picks a machine.
    static let machineKey = "gram.orchestratorMachine"
    static let agentKey = "gram.orchestratorAgent"
    static let defaultAgent = "orchestrator"
    /// The orchestrator tab last open (`OrchestratorTab.name`).
    static let selectedTabKey = "gram.selectedOrchestratorTab"
}

/// The orchestrators Gram shows as tabs, as the Gram machine lists them
/// (`~/.config/herdr/gram-tabs.json`, `OrchestratorTab`). The last list read is kept with the
/// machine it came from, so the tabs show at launch before the machine answers, and never
/// for another machine. Empty: Gram is the one orchestrator Settings names.
@MainActor
final class OrchestratorTabsStore: ObservableObject {
    static let shared = OrchestratorTabsStore()
    private static let cacheKey = "gram.orchestratorTabs.v2"

    private struct Read: Codable, Equatable {
        /// `SavedHost.connectionKey` of the Gram machine the list came from.
        var machine: String
        var tabs: [OrchestratorTab]
        var problem: String?
    }

    @Published private var read: Read?
    /// Only the latest read lands: an earlier one that answers later is dropped.
    private var reads = 0

    init() {
        read = UserDefaults.standard.data(forKey: Self.cacheKey).flatMap { try? JSONDecoder().decode(Read.self, from: $0) }
    }

    /// The tabs `machine` listed last; none for a machine that has not answered here.
    func tabs(for machine: String) -> [OrchestratorTab] {
        #if DEBUG
        // UI tests: a list without a machine to read it from.
        if let json = ProcessInfo.processInfo.environment["HERDR_DEBUG_GRAM_TABS"] {
            return (try? OrchestratorTab.parse(Data(json.utf8))) ?? []
        }
        #endif
        return read?.machine == machine ? read!.tabs : []
    }

    /// Why `machine`'s list could not be read, while it could not.
    func problem(for machine: String) -> String? { read?.machine == machine ? read?.problem : nil }

    /// Reads the list again from the Gram machine. A machine without the file empties it. A
    /// read that comes back after Gram moved, or after a later read started, is dropped.
    func refresh(_ host: SavedHost, from client: HerdrClient) async {
        reads += 1
        let mine = reads
        let machine = host.connectionKey
        var next = Read(machine: machine, tabs: tabs(for: machine))
        do {
            next.tabs = try await client.gramTabs() ?? []
        } catch {
            next.problem = "gram-tabs.json: \(error.localizedDescription)"
        }
        let gram = UserDefaults.standard.string(forKey: OrchestratorPreference.machineKey)
        guard mine == reads,
              SavedHostsStore.shared.hosts.first(where: { $0.id.uuidString == gram })?.connectionKey == machine,
              next != read else { return }
        read = next
        UserDefaults.standard.set(try? JSONEncoder().encode(next), forKey: Self.cacheKey)
    }

    /// Return can be pressed while Gram is unmounted. Restore the listed
    /// destination when it still exists. The call panel works without it.
    func selectCallDestination(_ destination: String) {
        let hosts = SavedHostsStore.shared.hosts
        let gram = UserDefaults.standard.string(forKey: OrchestratorPreference.machineKey)
        guard let machine = hosts.first(where: { $0.id.uuidString == gram }) else { return }
        for tab in tabs(for: machine.connectionKey) {
            guard let host = Self.machine(for: tab, gramMachine: machine, in: hosts),
                  host.connectionKey + "/" + tab.agentName == destination else { continue }
            UserDefaults.standard.set(tab.name, forKey: OrchestratorPreference.selectedTabKey)
            return
        }
    }

    /// The saved machine a tab names exactly (`MachineName.pick`), when exactly one does; the
    /// Gram machine when the tab names none.
    static func machine(for tab: OrchestratorTab, gramMachine: SavedHost, in hosts: [SavedHost]) -> SavedHost? {
        guard let name = tab.machine?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return gramMachine
        }
        return MachineName.pick(name, among: hosts.map { ($0.label, $0.host) }).map { hosts[$0] }
    }
}

/// Gram: a conversation with each orchestrator, the long-lived agents that track the work on
/// every machine. Each is the agent's own chat page (the transcript, the composer that sends
/// straight into its session, the terminal behind the switch), reached over a connection of
/// its own, so it is the same whichever machine is open in Agents. With more than one listed
/// (`OrchestratorTabsStore`), pills on top pick which. A page once opened stays mounted
/// behind the others, so a draft or a staged file waits there.
struct GramTab: View {
    /// Whether the tab is on screen: the page holds the keyboard and the pane's width only then.
    let isActive: Bool
    /// The phone picks an orchestrator with pills; a wide layout lists them in its sidebar
    /// (`GramOrchestratorList`).
    var showsPills = true
    @ObservedObject private var reader = GramReadAloud.shared
    @ObservedObject private var saved = SavedHostsStore.shared
    @ObservedObject private var store = OrchestratorTabsStore.shared
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(OrchestratorPreference.agentKey) private var agentName = OrchestratorPreference.defaultAgent
    @AppStorage(OrchestratorPreference.selectedTabKey) private var selectedName = ""
    /// The pages opened since Gram's machine was picked, by destination.
    @State private var opened: [String] = []
    @State private var isMountedForCall = false
    @State private var callTarget: VoiceCallTarget?
    private var call: VoiceCallController { .shared }
    private var shownKey: String? { (try? current?.get())?.key }
    private var shownTarget: VoiceCallTarget? {
        guard isMountedForCall, isActive, callTarget?.identity.destination == shownKey else { return nil }
        return callTarget
    }

    private var machine: SavedHost? { saved.hosts.first { $0.id.uuidString == machineID } }
    private var tabs: [OrchestratorTab] { store.tabs(for: machine?.connectionKey ?? "") }
    private var selected: OrchestratorTab? { tabs.first { $0.name == selectedName } ?? tabs.first }

    /// Where a page talks to: what its identity, and so its connection and draft, hang on.
    private struct Destination: Hashable {
        let host: SavedHost
        let agent: String
        let picksMachine: Bool
        var key: String { host.connectionKey + "/" + agent }
    }

    /// The page on show, or why there is none.
    private var current: Result<Destination, Problem>? {
        guard let machine else { return nil }
        guard let tab = selected else {
            return .success(Destination(host: machine, agent: agentName, picksMachine: true))
        }
        guard let host = OrchestratorTabsStore.machine(for: tab, gramMachine: machine, in: saved.hosts) else {
            return .failure(Problem(text: "Machine not found: no single machine saved on this device has the label or host “\(tab.machine ?? "")”. Save it in Settings → Machines, or write its saved host exactly in gram-tabs.json. Nothing is sent from this tab until then."))
        }
        return .success(Destination(host: host, agent: tab.agentName, picksMachine: false))
    }

    private struct Problem: Error { let text: String }

    /// Every page to keep mounted: the current one and those opened before it, once each.
    private var mounted: [Destination] {
        guard let machine else { return [] }
        let all = tabs.compactMap { tab in
            OrchestratorTabsStore.machine(for: tab, gramMachine: machine, in: saved.hosts)
                .map { Destination(host: $0, agent: tab.agentName, picksMachine: false) }
        } + (tabs.isEmpty ? [Destination(host: machine, agent: agentName, picksMachine: true)] : [])
        let shown = (try? current?.get())?.key
        var seen = Set<String>()
        return all.filter { ($0.key == shown || opened.contains($0.key)) && seen.insert($0.key).inserted }
    }

    var body: some View {
        VStack(spacing: 0) {
            if machine != nil {
                HStack(spacing: 0) {
                    // Even one: its pill names the orchestrator the file put in place of Settings' one.
                    if showsPills, !tabs.isEmpty { pills } else { Spacer() }
                    callButton
                    GramReadAloudButton()
                        .disabled(call.active)
                        .opacity(call.active ? 0.45 : 1)
                        .padding(.trailing, 8)
                }
                .padding(.vertical, showsPills && !tabs.isEmpty ? 8 : 2)
                if !call.active, let note = reader.note {
                    Text(verbatim: note)
                        .font(Typography.app(12))
                        .foregroundStyle(Palette.textFaint)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
            }
            if let problem = store.problem(for: machine?.connectionKey ?? "") {
                Text(verbatim: problem)
                    .font(Typography.app(12))
                    .foregroundStyle(Palette.textFaint)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
            ZStack {
                Palette.groundMachine.ignoresSafeArea()
                if machine == nil {
                    ScrollView { GramMachinePicker().padding(20) }
                } else {
                    let shown = try? current?.get()
                    ForEach(mounted, id: \.key) { page in
                        let on = page.key == shown?.key
                        OrchestratorPage(machine: page.host, agentName: page.agent, isActive: isActive && on,
                                         picksMachine: page.picksMachine)
                            .opacity(on ? 1 : 0)
                            .allowsHitTesting(on)
                            .accessibilityHidden(!on)
                    }
                    if case .failure(let problem) = current { note(problem.text) }
                }
            }
        }
        .background(Palette.groundMachine.ignoresSafeArea())
        .onPreferenceChange(VoiceCallTargetKey.self) { callTarget = $0 }
        .onAppear { isMountedForCall = true }
        .onChange(of: shownTarget) { _, target in
            if isMountedForCall { call.adopt(target) }
        }
        .onDisappear {
            isMountedForCall = false
            call.adopt(nil)
        }
        .onChange(of: machine?.connectionKey, initial: true) { _, _ in opened = [] }
        .onChange(of: (try? current?.get())?.key, initial: true) { _, key in
            if let key, !opened.contains(key) { opened.append(key) }
        }
        .task(id: "\(machine?.connectionKey ?? "")/\(isActive)") {
            guard isActive, let machine, let client = FleetClients.shared.client(for: machine) else { return }
            await store.refresh(machine, from: client)
        }
    }

    @ViewBuilder private var callButton: some View {
        if call.owns(shownTarget) {
            Button { call.expanded = true } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Palette.orchestrator)
                    .frame(width: 40, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show call with \(call.name)")
        } else if !call.active, let target = shownTarget, target.canStart {
            let label = selected?.name ?? agentName
            Button { call.start(target, name: label) } label: {
                Image(systemName: "phone.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.orchestrator)
                    .frame(width: 40, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("Call \(label)")
            .accessibilityIdentifier("gram-call-start")
        }
    }

    private func key(for tab: OrchestratorTab) -> String? {
        guard let machine, let host = OrchestratorTabsStore.machine(for: tab, gramMachine: machine, in: saved.hosts)
        else { return nil }
        return host.connectionKey + "/" + tab.agentName
    }

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tabs) { tab in
                    let on = tab == selected
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedName = tab.name
                    } label: {
                        HStack(spacing: 6) {
                            if call.active, key(for: tab) == call.destination {
                                Circle().fill(Palette.done).frame(width: 7, height: 7)
                            }
                            Text(verbatim: tab.name)
                        }
                        .font(Typography.app(15, .medium))
                        .foregroundStyle(on ? Palette.ground : Palette.text)
                        .lineLimit(1)
                        .padding(.horizontal, 13)
                        .frame(minHeight: 34)
                        .background(Capsule().fill(on ? Palette.text : Palette.surface))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityIdentifier("gram-tab-\(tab.name)")
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Typography.app(15))
            .foregroundStyle(Palette.textDim)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.groundMachine)
    }
}

/// What each orchestrator's conversation has shown, for Gram's unread marks: by destination
/// (`SavedHost.connectionKey + "/" + agent name`), the newest turn completion (herdr's clock,
/// ms) its chat transcript displayed (`TerminalPaneContent.onTranscriptSeen`), in either
/// layout; the sidebar reads it.
@MainActor
final class OrchestratorReadMarks: ObservableObject {
    static let shared = OrchestratorReadMarks()
    private static let key = "gram.orchestratorReadTurn"
    @Published private(set) var marks: [String: Int64]

    init() { marks = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Int64] ?? [:] }

    /// The conversation showed every turn completed up to `done`.
    func mark(_ destination: String, _ done: Int64) {
        guard done > marks[destination] ?? -1 else { return }
        marks[destination] = done
        UserDefaults.standard.set(marks, forKey: Self.key)
    }

    /// A destination met for the first time starts read: what it did before is not news.
    func adopt(_ destination: String, _ done: Int64) {
        if marks[destination] == nil { mark(destination, done) }
    }

    func isUnread(_ destination: String, _ done: Int64?) -> Bool {
        guard let done, let read = marks[destination] else { return false }
        return done > read
    }
}

/// Finds an orchestrator's agent on its machine, for its page and for Gram's sidebar.
enum OrchestratorLookup {
    struct Match {
        let lookupID = UUID()
        let client: HerdrClient
        let agent: AgentInfo
        let capabilities: ServerCapabilities?
        var voiceCallCapable = false

        /// The mounted terminal intentionally retains its own agent for input
        /// routing. Voice always uses the harness and name from this lookup.
        func voiceIdentity(destination: String, named expected: String) -> VoiceCallIdentity? {
            guard let name = agent.name, name == expected, agent.archived == nil,
                  agent.machineID == nil, PaneInputChannel.canStream(pane: agent.paneID),
                  AgentChatSupport.isAgy(agent.agent) else { return nil }
            return VoiceCallIdentity(destination: destination, session: agent.session, agent: name, paneID: agent.paneID)
        }
    }

    /// The session it was found in last first, then every other running one (the default
    /// first). Agent names are the machine's, so the first live match is the agent. A session
    /// that could not be asked makes the search fail rather than say the agent is gone, so
    /// the page in use stays.
    // ponytail: a miss costs a session listing and one agent list per running session.
    static func locate(_ agentName: String, on client: HerdrClient, last: String) async throws -> Match? {
        // Marked as another session's, as FeedAgentPage does: the avatar and the push mute
        // belong to the machine open in Agents, which may not be this one, under pane ids
        // that can repeat across machines, so the page does not offer them.
        func look(_ session: String) async throws -> Match? {
            guard let sessionClient = session == "default" ? client : client.forSession(session) else { return nil }
            let listing = try await sessionClient.agentListing()
            return listing.agents
                .first { $0.name == agentName && $0.archived == nil && !$0.paneID.isEmpty }
                .map { Match(client: sessionClient, agent: $0.inSession(session),
                             capabilities: listing.originCapabilities) }
        }
        var failure: Error?
        do {
            if let hit = try await look(last) { return hit }
        } catch {
            failure = error
        }
        let sessions: [HerdrSession]
        do {
            sessions = try await client.listSessions()
        } catch TransportError.machineCommandFailed where last == "default" {
            // A herdr from before sessions: the default one is all there is.
            if let failure { throw failure }
            return nil
        }
        // The session it was in last has stopped: its failed look said nothing about the agent.
        if !sessions.contains(where: { $0.running && ($0.default ? "default" : $0.name) == last }) { failure = nil }
        for session in sessions where session.running {
            let name = session.default ? "default" : session.name
            guard name != last else { continue }
            do {
                if let hit = try await look(name) { return hit }
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
        return nil
    }
}

/// One orchestrator's page: its agent found by name in any running herdr session of its
/// machine, and found again when it comes back in another pane or session.
private struct OrchestratorPage: View {
    let machine: SavedHost
    let agentName: String
    let isActive: Bool
    /// Offers to pick another Gram machine while the agent is missing: only when the page is
    /// Settings' one orchestrator, not a listed tab's.
    let picksMachine: Bool
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(GramReadAloud.onKey) private var readAloud = false
    @State private var found: OrchestratorLookup.Match?
    @State private var problem: String?

    private var destination: String { machine.connectionKey + "/" + agentName }

    var body: some View {
        Group {
            if let found {
                TerminalPaneContent(client: found.client, paneID: found.agent.paneID,
                                    title: found.agent.name ?? agentName,
                                    agent: found.agent, isForeground: isActive,
                                    // The pane went away: look for the orchestrator again.
                                    onClose: { self.found = nil }, embedded: true,
                                    voiceIdentity: found.voiceIdentity(destination: destination, named: agentName),
                                    voiceCallCapable: found.voiceCallCapable,
                                    transcriptSeenAgent: agentName,
                                    onTranscriptSeen: { OrchestratorReadMarks.shared.mark(destination, $0) })
                    .id(machine.connectionKey + "/" + (found.agent.session ?? "") + "/" + found.agent.paneID)
            } else {
                looking
            }
        }
        .task(id: "\(machine.connectionKey)/\(agentName)/\(isActive)") { await follow() }
        .task(id: "\(destination)/\(isActive)/\(readAloud)/\(VoiceCallController.shared.active)/\(found?.agent.session ?? "")/\(found?.agent.paneID ?? "")") {
            await readReplies()
        }
    }

    /// While the speaker is on and the page is shown: each turn the agent finishes from now
    /// on, its final answer read by `GramReadAloud`. Every 3 s it fetches what herdr appended
    /// after its cursor (`FinishedReplies`), so the machine says what is new, and an answer is
    /// read whole, once, however many turns ended meanwhile. The page owns what is read until
    /// this ends, and gives it up the moment its task is cancelled, not when a fetch returns.
    private func readReplies() async {
        guard readAloud, !VoiceCallController.shared.active, isActive, let found else { return }
        let reader = GramReadAloud.shared
        let owner = reader.listen()
        defer { reader.release(owner) }
        await withTaskCancellationHandler {
            await followReplies(found.client, pane: found.agent.paneID, owner: owner)
        } onCancel: {
            Task { @MainActor in reader.release(owner) }
        }
    }

    private func followReplies(_ client: HerdrClient, pane: String, owner: UUID) async {
        let reader = GramReadAloud.shared
        var replies = FinishedReplies()
        var started = false
        // Where listening began is dated on the machine's clock, by how long the phone has listened.
        let began = ContinuousClock.now
        while !Task.isCancelled {
            do {
                var answers: [String]
                if started, let after = replies.after {
                    let page = try await client.agentTranscript(target: pane, after: after, cache: false)
                    try Task.checkCancellation()
                    guard let next = replies.next(page) else {   // another conversation in this pane
                        started = false
                        continue
                    }
                    answers = next
                } else {
                    // The newest page, and older ones while the follower needs them to tell
                    // what is new: back to a turn end already taken, or the conversation's start.
                    // How long it had listened when it asked: herdr's clock is read after that.
                    let listened = began.duration(to: .now).components
                    let newest = try await client.agentTranscript(target: pane, limit: 20, cache: false)
                    replies.meet(newest, listenedMs: UInt64(max(0, listened.seconds)) * 1000
                                 + UInt64(max(0, listened.attoseconds)) / 1_000_000_000_000_000)
                    var entries = newest.entries
                    var before = newest.before
                    while let cursor = before, replies.needsOlder(entries, session: newest.sessionID) {
                        let older = try await client.agentTranscript(target: pane, before: cursor, limit: 20, cache: false)
                        try Task.checkCancellation()
                        entries = older.entries + entries
                        before = older.before
                    }
                    try Task.checkCancellation()
                    answers = replies.start(entries, session: newest.sessionID, after: newest.after)
                    started = true
                    reader.available(owner)
                }
                for answer in answers { reader.say(answer, owner: owner) }
            } catch AgentTranscriptError.unsupported {
                // A fresh agent may have no transcript yet: asked again, and its first turns
                // are read once it has one (they end after listening began).
                reader.unavailable(owner)
                started = false
            } catch AgentTranscriptError.cursorExpired {
                started = false   // restarts after the last turn end taken
            } catch {
                // Asked again at the next look, from the same cursor. Before the first contact
                // nothing is followed yet: the speaker starts when it first reaches the agent.
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    /// Finds the orchestrator's pane by its agent name, and keeps finding it: an orchestrator
    /// that was restarted comes back in another pane, maybe in another session.
    private func follow() async {
        guard isActive else { return }
        guard let client = FleetClients.shared.client(for: machine) else {
            found?.voiceCallCapable = false
            problem = "This device holds no key or password for \(machine.label)."
            return
        }
        while !Task.isCancelled {
            var retrySoon = false
            do {
                let match = try await OrchestratorLookup.locate(agentName, on: client, last: found?.agent.session ?? "default")
                guard !Task.isCancelled else { return }
                // Chat follows the resolved pane immediately. Calling starts
                // disabled until this exact lookup proves support.
                found = match
                problem = match == nil ? "No agent named “\(agentName)” is running on \(machine.label)." : nil
                if let page = match, page.voiceIdentity(destination: destination, named: agentName) != nil {
                    if let listed = page.capabilities {
                        found?.voiceCallCapable = page.client.canMakeVoiceCalls && listed.voiceCall
                    } else {
                        do {
                            let available = try await page.client.voiceCallAvailable(listed: nil)
                            guard !Task.isCancelled else { return }
                            if found?.lookupID == page.lookupID { found?.voiceCallCapable = available }
                        } catch {
                            retrySoon = true
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                found?.voiceCallCapable = false
                retrySoon = true
                if found == nil { problem = error.localizedDescription }
            }
            try? await Task.sleep(nanoseconds: (found == nil || retrySoon ? 5 : 15) * 1_000_000_000)
        }
    }

    private var looking: some View {
        VStack(spacing: 12) {
            if let problem {
                Text(verbatim: problem)
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                Text(picksMachine ? "Gram keeps looking. Start the agent there, or pick another machine."
                                  : "Gram keeps looking. Start the agent there.")
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .multilineTextAlignment(.center)
            } else {
                ProgressView().tint(Palette.textDim)
                Text(verbatim: "Looking for \(agentName) on \(machine.label)")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
            }
            if picksMachine {
                Button("Pick another machine") { machineID = "" }
                    .font(Typography.app(15, .semibold))
                    .padding(.top, 6)
                    .accessibilityIdentifier("gram-change-machine")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gram-page-\(agentName)")
    }
}

/// Gram's first-run question, also shown when its machine is no longer saved: which machine
/// the orchestrator runs on.
struct GramMachinePicker: View {
    @ObservedObject private var saved = SavedHostsStore.shared
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(OrchestratorPreference.agentKey) private var agentName = OrchestratorPreference.defaultAgent

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Gram")
                .font(Typography.app(28, .bold))
                .foregroundStyle(Palette.text)
            Text("One conversation with your orchestrator, the agent that tracks the work on all your machines. Which machine does it run on?")
                .font(Typography.app(15))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(saved.hosts) { host in
                    Button {
                        machineID = host.id.uuidString
                    } label: {
                        HStack {
                            Text(verbatim: host.label).font(Typography.app(17)).foregroundStyle(Palette.text)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Palette.textFaint)
                        }
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("gram-machine-\(host.label)")
                    if host.id != saved.hosts.last?.id {
                        Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.leading, 18)
                    }
                }
            }
            // The Settings group look (`settingsGroup`, private to HerdrApp.swift).
            .background(Palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Palette.hairlineQuiet, lineWidth: 1))
            Text(verbatim: "Gram talks to the agent named “\(agentName)” there, or, when ~/.config/herdr/gram-tabs.json there lists orchestrators, to each of them in a tab of its own. If the machine is not listed, add it in Settings → Machines.")
                .font(Typography.app(12))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity)
    }
}

/// Gram's sidebar on a wide layout (regular width: iPad, Mac): one row per orchestrator, with its
/// machine, what it is doing and for how long, and a dot when it finished a turn its Chat has not
/// shown live yet (`TerminalPaneContent.onTranscriptSeen`). The row picked is the conversation in the detail column (`GramTab`, no pills).
struct GramOrchestratorList: View {
    @ObservedObject private var saved = SavedHostsStore.shared
    @ObservedObject private var store = OrchestratorTabsStore.shared
    @ObservedObject private var reads = OrchestratorReadMarks.shared
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(OrchestratorPreference.agentKey) private var agentName = OrchestratorPreference.defaultAgent
    @AppStorage(OrchestratorPreference.selectedTabKey) private var selectedName = ""
    /// The last look at each destination (`Row.key`).
    @State private var looks: [String: Look] = [:]
    @State private var now = Date()
    private enum Look {
        case found(AgentInfo)
        case absent
        case failed
    }

    private struct Row: Identifiable {
        let name: String
        let host: SavedHost?
        let agent: String
        /// What the tab names as its machine, for a row whose machine is not saved here.
        let machineName: String?
        var id: String { name }
        /// The destination: saved machine and agent. Nil when the machine is not saved here.
        var key: String? { host.map { $0.connectionKey + "/" + agent } }
    }

    private var machine: SavedHost? { saved.hosts.first { $0.id.uuidString == machineID } }

    private var rows: [Row] {
        guard let machine else { return [] }
        let tabs = store.tabs(for: machine.connectionKey)
        guard !tabs.isEmpty else { return [Row(name: agentName, host: machine, agent: agentName, machineName: nil)] }
        return tabs.map { tab in
            Row(name: tab.name, host: OrchestratorTabsStore.machine(for: tab, gramMachine: machine, in: saved.hosts),
                agent: tab.agentName, machineName: tab.machine)
        }
    }

    /// The row on show, as `GramTab` picks it: the one named, else the first.
    private var selected: Row? { rows.first { $0.name == selectedName } ?? rows.first }

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                if machine == nil {
                    Text("Pick the machine your orchestrator runs on.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textDim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                }
                ForEach(rows) { row in item(row) }
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
        }
        .accessibilityIdentifier("gram-orchestrators")
        .task(id: rows.map { "\($0.name)=\($0.key ?? "")" }.joined(separator: ",")) { await follow() }
    }

    private func item(_ row: Row) -> some View {
        let on = row.name == selected?.name
        let look = row.key.flatMap { looks[$0] }
        let (word, needsYou) = state(look)
        return Button {
            selectedName = row.name
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.name)
                        .font(Typography.app(15, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .overlay(alignment: .trailing) {
                            if let key = row.key, key == VoiceCallController.shared.destination {
                                Circle().fill(Palette.orchestrator).frame(width: 7, height: 7).offset(x: 13)
                            }
                        }
                    Text(verbatim: row.host?.label ?? "“\(row.machineName ?? "")” not saved here")
                        .font(Typography.app(12))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(verbatim: row.host == nil ? "" : word)
                        .font(Typography.app(12, .medium))
                        .foregroundStyle(needsYou ? Palette.waiting : Palette.textDim)
                        .monospacedDigit()
                        .lineLimit(1)
                    if !on, let key = row.key, reads.isUnread(key, completed(row)) {
                        Circle().fill(Palette.brand).frame(width: 8, height: 8)
                            .accessibilityLabel("unread")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(on ? Palette.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("gram-row-\(row.name)")
    }

    /// The Agents list's words for the state ("needs you", "working", "offline"…) and its age;
    /// "?" after a state the agent's machine could not confirm. Amber only for a confirmed
    /// "needs you".
    private func state(_ look: Look?) -> (String, Bool) {
        switch look {
        case nil: return ("", false)
        case .absent?: return ("not running", false)
        case .failed?: return ("can't reach", false)
        case .found(let info)?:
            let row = AgentRow(info: info)
            let unconfirmed = row.showsUnconfirmedMarker
            let word = info.isUnreachable ? "offline" : row.group.label + (unconfirmed ? "?" : "")
            let age = compactTimeInState(sinceUnixMs: info.statusSinceUnixMs, nowUnixMs: UInt64(now.timeIntervalSince1970 * 1000))
            return (age.map { "\(word) \($0)" } ?? word, row.group == .needsYou && !unconfirmed && !info.isUnreachable)
        }
    }

    private func completed(_ row: Row) -> Int64? {
        guard let key = row.key, case .found(let info)? = looks[key] else { return nil }
        return info.lastCompletedTurn?.completedUnixMs
    }

    /// Looks up every row's agent now, then each again 15 s after its answer, so a machine
    /// that is slow to answer holds back only its own rows. A destination met for the first
    /// time starts read.
    // ponytail: the open page looks its own agent up too; share one lookup if the extra
    // listing ever matters.
    private func follow() async {
        var sessions: [String: String] = [:]
        await withTaskGroup(of: (String, Look?, String?).self) { group in
            @MainActor func schedule(_ row: Row, after seconds: UInt64) {
                guard let key = row.key, let host = row.host else { return }
                let client = FleetClients.shared.client(for: host)
                if client == nil { looks[key] = .failed }
                let last = sessions[key] ?? "default", agent = row.agent
                group.addTask {
                    try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                    // Without a client (no key here yet) only the wait: then it is asked again.
                    guard !Task.isCancelled, let client else { return (key, nil, nil) }
                    do {
                        guard let hit = try await OrchestratorLookup.locate(agent, on: client, last: last) else {
                            return (key, .absent, nil)
                        }
                        return (key, .found(hit.agent), hit.agent.session)
                    } catch {
                        return (key, .failed, nil)
                    }
                }
            }
            for row in rows { schedule(row, after: 0) }
            for await (key, look, session) in group {
                // A replaced loop's answers may belong to a list that changed.
                guard !Task.isCancelled else { return }
                now = Date()
                if let look { looks[key] = look }
                if let session { sessions[key] = session }
                guard let row = rows.first(where: { $0.key == key }) else { continue }
                if case .found(let info)? = look { reads.adopt(key, info.lastCompletedTurn?.completedUnixMs ?? 0) }
                schedule(row, after: 15)
            }
        }
    }
}
