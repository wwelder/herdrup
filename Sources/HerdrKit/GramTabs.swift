import Foundation

/// One orchestrator Gram shows as a tab of its own: an agent found by its herdr name on a
/// machine, in whichever of that machine's sessions runs it, so a restarted pane keeps its tab.
/// Listed in `gram-tabs.json` in herdr's config folder on the Gram machine, for example
/// `[{"name":"fleet","agent":"orchestrator"},{"name":"safety","machine":"r2"}]`.
public struct OrchestratorTab: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The tab's title.
    public let name: String
    /// A saved machine's label or host; nil is the Gram machine itself.
    public let machine: String?
    /// The agent's herdr name; nil is `name`.
    public let agent: String?

    public var id: String { name }
    public var agentName: String { agent ?? name }

    public init(name: String, machine: String? = nil, agent: String? = nil) {
        self.name = name
        self.machine = machine
        self.agent = agent
    }

    /// The file's tabs, in its order, without blank or repeated names. A file that does not
    /// read as a list of tabs throws, so a typo shows rather than emptying Gram.
    public static func parse(_ data: Data) throws -> [OrchestratorTab] {
        var seen = Set<String>()
        return try JSONDecoder().decode([OrchestratorTab].self, from: data).filter { tab in
            !tab.name.trimmingCharacters(in: .whitespaces).isEmpty && seen.insert(tab.name).inserted
        }
    }
}

extension APIError {
    /// The refusal for an input box that cannot be checked (not on screen whole, or an older
    /// server that returned `invalid_request` for `agent.prompt_into_empty_box`).
    public static let inputBoxUnread = APIError(code: "input_box_unread", message: "the agent's input box could not be checked")
}
