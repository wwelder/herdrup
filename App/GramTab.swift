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
/// (`~/.config/herdr/gram-tabs.json`, `OrchestratorTab`). The last list read is kept, so the
/// tabs show at launch before the machine answers. Empty: Gram is the one orchestrator
/// Settings names.
@MainActor
final class OrchestratorTabsStore: ObservableObject {
    static let shared = OrchestratorTabsStore()
    private static let cacheKey = "gram.orchestratorTabs"

    @Published private(set) var tabs: [OrchestratorTab]
    /// Why the list could not be read, while it could not.
    @Published private(set) var problem: String?

    init() {
        tabs = UserDefaults.standard.data(forKey: Self.cacheKey)
            .flatMap { try? JSONDecoder().decode([OrchestratorTab].self, from: $0) } ?? []
    }

    /// Reads the list again from the Gram machine. A machine without the file empties it.
    func refresh(from client: HerdrClient) async {
        do {
            let read = try await client.gramTabs() ?? []
            problem = nil
            guard read != tabs else { return }
            tabs = read
            UserDefaults.standard.set(try? JSONEncoder().encode(read), forKey: Self.cacheKey)
        } catch {
            problem = "gram-tabs.json: \(error.localizedDescription)"
        }
    }

    /// The saved machine a tab names, by label or host; the Gram machine when it names none.
    static func machine(for tab: OrchestratorTab, gramMachine: SavedHost?, in hosts: [SavedHost]) -> SavedHost? {
        guard let name = tab.machine?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty else {
            return gramMachine
        }
        return hosts.first { $0.label.lowercased() == name }
            ?? hosts.first { (HostEndpoint.parse($0.host)?.host ?? $0.host).lowercased() == name }
    }
}

/// Gram: a conversation with each orchestrator, the long-lived agents that track the work on
/// every machine. Each is the agent's own chat page (the transcript, the composer that sends
/// straight into its session, the terminal behind the switch), reached over a connection of
/// its own, so it is the same whichever machine is open in Agents. With more than one listed
/// (`OrchestratorTabsStore`), pills on top pick which.
struct GramTab: View {
    /// Whether the tab is on screen: the page holds the keyboard and the pane's width only then.
    let isActive: Bool
    @ObservedObject private var saved = SavedHostsStore.shared
    @ObservedObject private var store = OrchestratorTabsStore.shared
    @AppStorage(OrchestratorPreference.machineKey) private var machineID = ""
    @AppStorage(OrchestratorPreference.agentKey) private var agentName = OrchestratorPreference.defaultAgent
    @AppStorage(OrchestratorPreference.selectedTabKey) private var selectedName = ""

    private var machine: SavedHost? { saved.hosts.first { $0.id.uuidString == machineID } }
    private var selected: OrchestratorTab? { store.tabs.first { $0.name == selectedName } ?? store.tabs.first }

    var body: some View {
        VStack(spacing: 0) {
            if machine != nil, store.tabs.count > 1 {
                pills.padding(.vertical, 8)
            }
            if machine != nil, let problem = store.problem {
                Text(verbatim: problem)
                    .font(Typography.app(12))
                    .foregroundStyle(Palette.textFaint)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
            ZStack {
                Palette.groundMachine.ignoresSafeArea()
                if let machine {
                    if let tab = selected {
                        if let host = OrchestratorTabsStore.machine(for: tab, gramMachine: machine, in: saved.hosts) {
                            OrchestratorPage(machine: host, agentName: tab.agentName, isActive: isActive, picksMachine: false)
                                .id(tab.name)
                        } else {
                            note("No saved machine is named “\(tab.machine ?? "")” on this device. Add it in Settings → Machines.")
                        }
                    } else {
                        OrchestratorPage(machine: machine, agentName: agentName, isActive: isActive, picksMachine: true)
                    }
                } else {
                    ScrollView { GramMachinePicker().padding(20) }
                }
            }
        }
        .background(Palette.groundMachine.ignoresSafeArea())
        .task(id: "\(machineID)/\(isActive)") {
            guard isActive, let machine, let client = FleetClients.shared.client(for: machine) else { return }
            await store.refresh(from: client)
        }
    }

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.tabs) { tab in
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
                    .id(machine.id.uuidString + "/" + (found.agent.session ?? "") + "/" + found.agent.paneID)
            } else {
                looking
            }
        }
        .task(id: "\(machine.id)/\(agentName)/\(isActive)") { await follow() }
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
                let match = try await locate(on: client)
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

    /// The session it was found in last first, then the default one, then every other
    /// running one. Agent names are the machine's, so the first match is the agent.
    // ponytail: a miss costs a session listing and one agent list per running session.
    private func locate(on client: HerdrClient) async throws -> (client: HerdrClient, agent: AgentInfo)? {
        // Marked as another session's, as FeedAgentPage does: the avatar and the push mute
        // belong to the machine open in Agents, which may not be this one, under pane ids
        // that can repeat across machines, so the page does not offer them.
        func look(_ session: String) async throws -> (client: HerdrClient, agent: AgentInfo)? {
            guard let sessionClient = session == "default" ? client : client.forSession(session) else { return nil }
            return try await sessionClient.agentList().first { $0.name == agentName }
                .map { (sessionClient, $0.inSession(session)) }
        }
        let last = found?.agent.session ?? "default"
        var firstError: Error?
        do {
            if let hit = try await look(last) { return hit }
        } catch {
            firstError = error
        }
        let sessions: [HerdrSession]
        do {
            sessions = try await client.listSessions()
        } catch {
            // A herdr from before sessions: the default one is all there is.
            if let firstError { throw firstError }
            return last == "default" ? nil : try await look("default")
        }
        for session in sessions where session.running && session.name != last {
            if let hit = try? await look(session.default ? "default" : session.name) { return hit }
        }
        return nil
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
            Text(verbatim: "Gram talks to the agent named “\(agentName)” there. If the machine is not listed, add it in Settings → Machines.")
                .font(Typography.app(12))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity)
    }
}
