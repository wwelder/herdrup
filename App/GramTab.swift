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
    func feedList(for host: SavedHost) async throws -> [FeedCardFile]? {
        guard let client = client(for: host) else { return nil }
        do {
            let cards = try await client.feedList()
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
                let cards = try await client.feedList()
                feedMoved[host.id] = nil
                return cards
            }
            let cards = try await other.feedList()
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
    func tabs(for machine: String) -> [OrchestratorTab] { read?.machine == machine ? read!.tabs : [] }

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

    /// The saved machine a tab names: the one whose label, host or host without its port is
    /// that name, when exactly one is; the Gram machine when it names none.
    static func machine(for tab: OrchestratorTab, gramMachine: SavedHost, in hosts: [SavedHost]) -> SavedHost? {
        guard let name = tab.machine?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty else {
            return gramMachine
        }
        let named = hosts.filter { host in
            [host.label, host.host, HostEndpoint.parse(host.host)?.host ?? host.host]
                .contains { $0.lowercased() == name }
        }
        return named.count == 1 ? named[0] : nil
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
    @ObservedObject private var saved = SavedHostsStore.shared
    @ObservedObject private var store = OrchestratorTabsStore.shared
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(OrchestratorPreference.agentKey) private var agentName = OrchestratorPreference.defaultAgent
    @AppStorage(OrchestratorPreference.selectedTabKey) private var selectedName = ""
    /// The pages opened since Gram's machine was picked, by destination.
    @State private var opened: [String] = []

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
            return .failure(Problem(text: "No single saved machine is named “\(tab.machine ?? "")” on this device. Name it once in Settings → Machines, or use its host in gram-tabs.json."))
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
            // Even one: its pill names the orchestrator the file put in place of Settings' one.
            if showsPills, machine != nil, !tabs.isEmpty {
                pills.padding(.vertical, 8)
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
        .onChange(of: machine?.connectionKey, initial: true) { _, _ in opened = [] }
        .onChange(of: (try? current?.get())?.key, initial: true) { _, key in
            if let key, !opened.contains(key) { opened.append(key) }
        }
        .task(id: "\(machine?.connectionKey ?? "")/\(isActive)") {
            guard isActive, let machine, let client = FleetClients.shared.client(for: machine) else { return }
            await store.refresh(machine, from: client)
        }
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
                        Text(verbatim: tab.name)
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

/// Finds an orchestrator's agent on its machine, for its page and for Gram's sidebar.
enum OrchestratorLookup {
    /// The session it was found in last first, then every other running one (the default
    /// first). Agent names are the machine's, so the first live match is the agent. A session
    /// that could not be asked makes the search fail rather than say the agent is gone, so
    /// the page in use stays.
    // ponytail: a miss costs a session listing and one agent list per running session.
    static func locate(_ agentName: String, on client: HerdrClient, last: String) async throws -> (client: HerdrClient, agent: AgentInfo)? {
        // Marked as another session's, as FeedAgentPage does: the avatar and the push mute
        // belong to the machine open in Agents, which may not be this one, under pane ids
        // that can repeat across machines, so the page does not offer them.
        func look(_ session: String) async throws -> (client: HerdrClient, agent: AgentInfo)? {
            guard let sessionClient = session == "default" ? client : client.forSession(session) else { return nil }
            return try await sessionClient.agentList()
                .first { $0.name == agentName && $0.archived == nil && !$0.paneID.isEmpty }
                .map { (sessionClient, $0.inSession(session)) }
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
    @State private var found: (client: HerdrClient, agent: AgentInfo)?
    @State private var problem: String?

    var body: some View {
        Group {
            if let found {
                TerminalPaneContent(client: found.client, paneID: found.agent.paneID,
                                    title: found.agent.name ?? agentName,
                                    agent: found.agent, isForeground: isActive,
                                    // The pane went away: look for the orchestrator again.
                                    onClose: { self.found = nil }, embedded: true)
                    .id(machine.connectionKey + "/" + (found.agent.session ?? "") + "/" + found.agent.paneID)
            } else {
                looking
            }
        }
        .task(id: "\(machine.connectionKey)/\(agentName)/\(isActive)") { await follow() }
    }

    /// Finds the orchestrator's pane by its agent name, and keeps finding it: an orchestrator
    /// that was restarted comes back in another pane, maybe in another session.
    private func follow() async {
        guard isActive else { return }
        guard let client = FleetClients.shared.client(for: machine) else {
            problem = "This device holds no key or password for \(machine.label)."
            return
        }
        while !Task.isCancelled {
            do {
                let match = try await OrchestratorLookup.locate(agentName, on: client, last: found?.agent.session ?? "default")
                if match?.agent.paneID != found?.agent.paneID || match?.agent.session != found?.agent.session {
                    found = match
                }
                problem = match == nil ? "No agent named “\(agentName)” is running on \(machine.label)." : nil
            } catch {
                if found == nil { problem = error.localizedDescription }
            }
            try? await Task.sleep(nanoseconds: (found == nil ? 5 : 30) * 1_000_000_000)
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

/// Gram's sidebar on a wide layout (iPad, Mac): one row per orchestrator, with its machine,
/// what it is doing and for how long, and a dot when it finished a turn since you last had it
/// open. The row picked is the conversation in the detail column (`GramTab`, without pills).
struct GramOrchestratorList: View {
    @ObservedObject private var saved = SavedHostsStore.shared
    @ObservedObject private var store = OrchestratorTabsStore.shared
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(OrchestratorPreference.agentKey) private var agentName = OrchestratorPreference.defaultAgent
    @AppStorage(OrchestratorPreference.selectedTabKey) private var selectedName = ""
    /// What each row's agent was doing at the last look, by row name; nil while not running.
    @State private var agents: [String: AgentInfo?] = [:]
    /// Rows whose last look failed (machine unreachable, herdr not answering).
    @State private var unreachable: Set<String> = []
    @State private var now = Date()
    /// When each conversation was last open here (ms), by `Row.key`: a turn completed after
    /// it is unread.
    @State private var seen: [String: Int64] = UserDefaults.standard.dictionary(forKey: Self.seenKey) as? [String: Int64] ?? [:]
    private static let seenKey = "gram.orchestratorSeenAt"

    private struct Row: Identifiable {
        let name: String
        let host: SavedHost?
        let agent: String
        /// What the tab names as its machine, for a row whose machine is not saved here.
        let machineName: String?
        var id: String { name }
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
    private var selected: String? { rows.first { $0.name == selectedName }?.name ?? rows.first?.name }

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
        .task(id: rows.map { ($0.key ?? $0.name) }.joined(separator: ",")) { await follow() }
    }

    private func item(_ row: Row) -> some View {
        let on = row.name == selected
        let info = agents[row.name] ?? nil
        return Button {
            selectedName = row.name
            markSeen(row)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.name)
                        .font(Typography.app(15, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Text(verbatim: row.host?.label ?? "“\(row.machineName ?? "")” not saved here")
                        .font(Typography.app(12))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(verbatim: row.host == nil ? "" : state(info, failed: unreachable.contains(row.name)))
                        .font(Typography.app(12, .medium))
                        .foregroundStyle(info?.agentStatus == "blocked" ? Palette.waiting : Palette.textDim)
                        .monospacedDigit()
                        .lineLimit(1)
                    if unread(row, info), !on {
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

    /// "working 5m", "needs you 2h", "idle 3d"; "not running" when no agent has the name.
    /// A failed look keeps the last state it had, else says so.
    private func state(_ info: AgentInfo?, failed: Bool) -> String {
        guard let info else { return failed ? "can't reach" : agents.isEmpty ? "" : "not running" }
        let word: String
        switch info.agentStatus {
        case "blocked": word = "needs you"
        case let status?: word = status
        case nil: word = "running"
        }
        let age = compactTimeInState(sinceUnixMs: info.statusSinceUnixMs, nowUnixMs: UInt64(now.timeIntervalSince1970 * 1000))
        return age.map { "\(word) \($0)" } ?? word
    }

    private func unread(_ row: Row, _ info: AgentInfo?) -> Bool {
        guard let key = row.key, let done = info?.lastCompletedTurn?.completedUnixMs else { return false }
        return done > seen[key] ?? .max
    }

    private func markSeen(_ row: Row) {
        guard let key = row.key else { return }
        seen[key] = Int64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(seen, forKey: Self.seenKey)
    }

    /// Looks up every row's agent now and every 15 s while the list shows. The row on show
    /// counts as read at each look; a row seen for the first time starts read.
    // ponytail: the open page looks its own agent up too (every 30 s); share one lookup if
    // the extra listing ever matters.
    private func follow() async {
        var sessions: [String: String] = [:]
        while !Task.isCancelled {
            let looked = await withTaskGroup(of: (String, AgentInfo??, String?).self) { group in
                for row in rows {
                    guard let host = row.host, let client = FleetClients.shared.client(for: host) else { continue }
                    let last = sessions[row.name] ?? "default"
                    group.addTask {
                        do {
                            let hit = try await OrchestratorLookup.locate(row.agent, on: client, last: last)
                            return (row.name, .some(hit?.agent), hit?.agent.session)
                        } catch {
                            // A look that failed keeps what the row showed.
                            return (row.name, nil, nil)
                        }
                    }
                }
                var all: [(String, AgentInfo??, String?)] = []
                for await one in group { all.append(one) }
                return all
            }
            now = Date()
            for (name, info, session) in looked {
                if let info { agents[name] = info; unreachable.remove(name) } else { unreachable.insert(name) }
                if let session { sessions[name] = session }
            }
            for row in rows {
                guard let key = row.key else { continue }
                if row.name == selected || seen[key] == nil { markSeen(row) }
            }
            try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
        }
    }
}
