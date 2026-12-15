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

/// What an agy pane's input box holds (`agent.read`, visible screen, ansi). agy draws the box
/// as a full-width rule, `>` and the draft, and a rule, all from the first column; the draft's
/// further lines are indented, so nothing typed can pass for a rule or the chevron. An empty
/// box shows a grey hint. The fleet's `fleet-prompt` refuses a prompt over typed text the same way,
/// because a prompt submits whatever is in the box with it.
public enum AgyInputBox {
    /// The typed text in the last box on screen, "" for an empty box (a grey hint counts as
    /// empty), nil when no whole box (both rules) is on screen.
    public static func typedText(inScreen ansi: String) -> String? {
        let lines = ansi.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { visible(String($0)) }
        func isRule(_ line: (all: String, typed: String)) -> Bool {
            let rule = line.all.replacingOccurrences(of: " +$", with: "", options: .regularExpression)
            return rule.count >= minimumRule && rule.allSatisfy { $0 == "─" }
        }
        guard let top = lines.indices.dropLast().last(where: { index in
            isRule(lines[index]) && lines[index + 1].all.hasPrefix(">")
        }) else { return nil }
        var draft: [String] = []
        var closed = false
        for index in (top + 1)..<lines.count {
            if isRule(lines[index]) { closed = true; break }
            var typed = lines[index].typed
            if index == top + 1, let chevron = typed.firstIndex(of: ">") {
                typed.removeSubrange(typed.startIndex...chevron)
            }
            draft.append(typed)
        }
        guard closed else { return nil }
        return draft.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The shortest line taken for the box's rule: agy draws it across the pane.
    static let minimumRule = 20

    /// The line's characters, and those not drawn grey or faint (a hint, not typing).
    private static func visible(_ line: String) -> (all: String, typed: String) {
        var all = "", typed = ""
        var grey = false
        var scalars = line.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if scalar == "\u{1B}" {
                // CSI: parameters up to a final byte; only SGR (`m`) changes how text is drawn.
                guard scalars.next() == "[" else { continue }
                var parameters = ""
                while let next = scalars.next() {
                    if (0x40...0x7E).contains(next.value) {
                        if next == "m" { grey = greyAfter(parameters, was: grey) }
                        break
                    }
                    parameters.unicodeScalars.append(next)
                }
                continue
            }
            if scalar == "\r" || scalar == "\u{A0}" { continue }
            all.unicodeScalars.append(scalar)
            if !grey { typed.unicodeScalars.append(scalar) }
        }
        return (all, typed)
    }

    /// Faint (2), bright black (90) or palette grey 8 start a hint; a reset (0, 22, 39 or
    /// none) or another foreground ends it.
    private static func greyAfter(_ parameters: String, was grey: Bool) -> Bool {
        let codes = parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        var grey = grey
        var index = 0
        while index < codes.count {
            switch codes[index] {
            case 0, 22, 39: grey = false
            case 2, 90: grey = true
            case 30...37, 91...97: grey = false
            case 38, 48, 58:
                // Foreground, background or underline colour, by palette index or RGB; only a
                // grey foreground is a hint.
                let foreground = codes[index] == 38
                if index + 2 < codes.count, codes[index + 1] == 5 {
                    if foreground { grey = codes[index + 2] == 8 }
                    index += 2
                } else if index + 4 < codes.count, codes[index + 1] == 2 {
                    if foreground { grey = false }
                    index += 4
                }
            default: break
            }
            index += 1
        }
        return grey
    }
}

extension APIError {
    /// The refusal for an agy box that is not on screen whole, or a screen that cannot be read.
    public static let inputBoxUnread = APIError(code: "input_box_unread", message: "the agent's input box could not be checked")
}

extension HerdrClient {
    /// Throws `input_box_has_text` when the agy pane's input box holds typed text, and
    /// `input_box_unread` unless its screen shows a whole box that is empty: a prompt would
    /// submit that text with it. Both are refusals before any write, so the caller's text is
    /// handed back.
    // ponytail: someone can still type between this read and the prompt; closing that needs
    // the check inside herdr's agent.prompt.
    public func requireEmptyAgyInputBox(pane: String) async throws {
        let screen: PaneRead
        do {
            screen = try await read(pane: pane, source: .visible, format: .ansi)
        } catch {
            throw APIError.inputBoxUnread
        }
        guard let typed = AgyInputBox.typedText(inScreen: screen.text) else {
            throw APIError.inputBoxUnread
        }
        if !typed.isEmpty {
            throw APIError(code: "input_box_has_text", message: "the agent's input box holds typed text")
        }
    }
}
