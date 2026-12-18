import Foundation

// Wire types for `agent.transcript` and `agent.answer` (herdr#306–#308): an omp agent's
// conversation read from its own session file, paged by turn, for the Chat view.
//
// Decoding is deliberately forgiving below the entry level: a newer server may add entry
// kinds, statuses or note sources, and one unfamiliar value must not fail a whole page
// (the view would fall back to "unavailable" for a conversation it can mostly show).

// MARK: - Params

/// Params of `agent.transcript`. `before` and `after` are mutually exclusive (the server
/// refuses both); neither asks for the newest page. `subagent` pages that subagent's own
/// conversation (owner only) instead of the agent's.
public struct AgentTranscriptParams: Encodable, Sendable, Equatable {
    public let target: String
    public let before: String?
    public let after: String?
    public let limit: UInt32?
    public let subagent: String?

    public init(target: String, before: String? = nil, after: String? = nil, limit: UInt32? = nil,
                subagent: String? = nil) {
        self.target = target
        self.before = before
        self.after = after
        self.limit = limit
        self.subagent = subagent
    }
}

struct AgentAnswerParams: Encodable, Sendable {
    let target: String
    let askID: String
    let option: String

    enum CodingKeys: String, CodingKey {
        case target, option
        case askID = "ask_id"
    }
}

// MARK: - Entries

/// Who wrote a user turn. A guest prompt arrives as `<name> (via HerdrUp): <text>`; the
/// server strips that prefix and reports the guest here instead.
public enum TranscriptAuthor: Sendable, Equatable {
    case owner
    case guest(name: String?)
}

public enum TranscriptStepStatus: String, Sendable, Equatable {
    case running, ok, error
}

public enum TranscriptNoteSource: String, Sendable, Equatable {
    case gitmoot
    case asyncResult = "async_result"
    case advisor
    case voiceCall = "voice_call"
    case other
}

public enum TranscriptTurnEndStatus: String, Sendable, Equatable {
    case done, error, aborted
}

public struct TranscriptStep: Sendable, Equatable {
    public let tool: String
    public let intent: String
    public let status: TranscriptStepStatus
    /// Owner only; at most 300 characters.
    public let detail: String?

    public init(tool: String, intent: String, status: TranscriptStepStatus, detail: String? = nil) {
        self.tool = tool
        self.intent = intent
        self.status = status
        self.detail = detail
    }
}

public struct TranscriptVoiceLine: Decodable, Sendable, Equatable {
    public enum Role: String, Decodable, Sendable { case user, talker }
    public let role: Role
    /// RFC 3339 as written by agy, including the original offset.
    public let at: String
    public let text: String
}

public struct TranscriptNote: Sendable, Equatable {
    public let source: TranscriptNoteSource
    public let title: String
    public let from: String?
    public let body: String
    public let voiceLines: [TranscriptVoiceLine]?

    /// Current daemons keep source "other" for compatibility. The first
    /// branch builds used a dedicated source, including for body-only notes.
    public var isVoiceCall: Bool { voiceLines != nil || source == .voiceCall }

    /// Literal bubble text, in display order. The cleaned body is only a
    /// fallback and may differ from the structured exchange.
    public var voiceText: String {
        guard let voiceLines, !voiceLines.isEmpty else { return body.isEmpty ? title : body }
        return voiceLines.map(\.text).joined(separator: "\n")
    }

    public init(source: TranscriptNoteSource, title: String, from: String? = nil, body: String,
                voiceLines: [TranscriptVoiceLine]? = nil) {
        self.source = source
        self.title = title
        self.from = from
        self.body = body
        self.voiceLines = voiceLines
    }
}

public struct TranscriptModel: Decodable, Sendable, Equatable {
    public let provider: String
    public let id: String
    /// The agent harness running this session (`"omp"`, `"agy"`, etc.).
    public let harness: String?
    /// The thinking (effort) level: minimal, low, medium, high, xhigh or max. Absent when
    /// thinking is off, or while `auto` has not picked a level yet.
    public let thinkingLevel: String?
    /// The level is omp's `auto`: `thinkingLevel` is what auto resolved to, if anything.
    public let thinkingAuto: Bool

    public init(provider: String, id: String, harness: String? = nil, thinkingLevel: String? = nil, thinkingAuto: Bool = false) {
        self.provider = provider
        self.id = id
        self.harness = harness
        self.thinkingLevel = thinkingLevel
        self.thinkingAuto = thinkingAuto
    }

    enum CodingKeys: String, CodingKey {
        case provider, id, harness
        case thinkingLevel = "thinking_level"
        case thinkingAuto = "thinking_auto"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(provider: try c.decode(String.self, forKey: .provider),
                  id: try c.decode(String.self, forKey: .id),
                  harness: try c.decodeIfPresent(String.self, forKey: .harness),
                  thinkingLevel: try c.decodeIfPresent(String.self, forKey: .thinkingLevel),
                  thinkingAuto: try c.decodeIfPresent(Bool.self, forKey: .thinkingAuto) ?? false)
    }

    /// Normalized harness prefix (`"omp"`, `"agy"`, etc.), preferring the wire field and
    /// falling back to the pane's agent kind when talking to an older herdr.
    private func resolvedHarness(fallback: String?) -> String? {
        let raw = (harness ?? fallback)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        return raw.lowercased()
    }

    /// The effort as the chat words it: "high", "high (auto)" once auto picked a level,
    /// "auto" before it has; nil without a level.
    public var effort: String? {
        switch (thinkingLevel, thinkingAuto) {
        case (let level?, false): return level
        case (let level?, true): return "\(level) (auto)"
        case (nil, true): return "auto"
        case (nil, false): return nil
        }
    }

    /// The chat's model line: "omp · claude-opus-5-5 · high", or without harness/effort when absent.
    public func label(harness fallback: String? = nil) -> String {
        [resolvedHarness(fallback: fallback), id, effort]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// "Model: omp, anthropic, claude-opus-5-5, effort high".
    public func accessibilityLabel(harness fallback: String? = nil) -> String {
        let prefix = resolvedHarness(fallback: fallback).map { "\($0), " } ?? ""
        return "Model: \(prefix)\(provider), \(id)" + (effort.map { ", effort \($0)" } ?? "")
    }
}

public struct TranscriptRecap: Decodable, Sendable, Equatable {
    public let turnID: String
    public let text: String
    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case text
    }
}

public enum TranscriptTaskStatus: String, Sendable, Equatable {
    case pending, completed, blocked, unknown
    case inProgress = "in_progress"
}

public struct TranscriptPlanItem: Decodable, Sendable, Equatable {
    public let text: String
    public let done: Bool
    public let status: TranscriptTaskStatus
    public let phase: String?
    public let blocker: String?

    public init(text: String, done: Bool, status: TranscriptTaskStatus? = nil,
                phase: String? = nil, blocker: String? = nil) {
        self.text = text
        self.status = status ?? (done ? .completed : .unknown)
        self.done = self.status == .completed
        self.phase = phase
        self.blocker = blocker
    }

    enum CodingKeys: String, CodingKey { case text, done, status, phase, blocker }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decodeIfPresent(String.self, forKey: .status).flatMap(TranscriptTaskStatus.init(rawValue:))
        self.init(text: try c.decode(String.self, forKey: .text),
                  done: try c.decodeIfPresent(Bool.self, forKey: .done) ?? false,
                  status: status,
                  phase: try c.decodeIfPresent(String.self, forKey: .phase),
                  blocker: try c.decodeIfPresent(String.self, forKey: .blocker))
    }
}

public struct TranscriptQuestion: Decodable, Sendable, Equatable {
    public let question: String
    public let options: [String]
    public let multi: Bool
    /// Index into `options` omp marked as its recommendation.
    public let recommended: Int?

    public init(question: String, options: [String], multi: Bool = false, recommended: Int? = nil) {
        self.question = question
        self.options = options
        self.multi = multi
        self.recommended = recommended
    }

    enum CodingKeys: String, CodingKey { case question, options, multi, recommended }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        multi = try c.decodeIfPresent(Bool.self, forKey: .multi) ?? false
        recommended = try c.decodeIfPresent(Int.self, forKey: .recommended)
    }
}

public struct TranscriptAsk: Sendable, Equatable {
    public let questions: [TranscriptQuestion]
    /// The options picked (`selectedOptions`); nil while unanswered.
    public let answer: [String]?

    public init(questions: [TranscriptQuestion], answer: [String]? = nil) {
        self.questions = questions
        self.answer = answer
    }
}

public struct TranscriptEntry: Decodable, Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case user(text: String, author: TranscriptAuthor)
        /// Markdown. `final` marks the turn's final answer; a non-final reply is text omp
        /// wrote before a tool call, a real mid-task update.
        case reply(text: String, final: Bool)
        case thinking(text: String)
        case step(TranscriptStep)
        case note(TranscriptNote)
        case plan([TranscriptPlanItem])
        case ask(TranscriptAsk)
        case turnEnd(status: TranscriptTurnEndStatus, error: String?)
        case summary(text: String)
        /// A kind this app does not know; ignored by the view (contract: clients MUST
        /// ignore unknown kinds).
        case unknown(String)
    }

    public let id: String
    public let tsMs: UInt64
    public let kind: Kind
    /// A turn end's place in its conversation (herdr's `seq`): a later turn end has a higher
    /// one, also after a reload or a rewind. 0 for other kinds, and from an older herdr.
    public let seq: UInt64

    public init(id: String, tsMs: UInt64, kind: Kind, seq: UInt64 = 0) {
        self.id = id
        self.tsMs = tsMs
        self.kind = kind
        self.seq = seq
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, text, author, final, tool, intent, status, detail, source, title, from, body
        case items, questions, answer, error, seq
        case voiceLines = "voice_lines"
        case tsMs = "ts_ms"
        case authorName = "author_name"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        tsMs = try c.decodeIfPresent(UInt64.self, forKey: .tsMs) ?? 0
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
        let kindName = try c.decode(String.self, forKey: .kind)
        func text() throws -> String { try c.decodeIfPresent(String.self, forKey: .text) ?? "" }
        switch kindName {
        case "user":
            let authorName = try c.decodeIfPresent(String.self, forKey: .authorName)
            let author: TranscriptAuthor = try c.decodeIfPresent(String.self, forKey: .author) == "guest"
                ? .guest(name: authorName) : .owner
            kind = .user(text: try text(), author: author)
        case "reply":
            kind = .reply(text: try text(), final: try c.decodeIfPresent(Bool.self, forKey: .final) ?? false)
        case "thinking":
            kind = .thinking(text: try text())
        case "step":
            let tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? ""
            let intent = try c.decodeIfPresent(String.self, forKey: .intent) ?? tool
            // An unfamiliar status is treated as finished: a step that never stops
            // "running" would keep a blue dot on forever.
            let status = (try c.decodeIfPresent(String.self, forKey: .status))
                .flatMap(TranscriptStepStatus.init(rawValue:)) ?? .ok
            kind = .step(TranscriptStep(tool: tool, intent: intent, status: status,
                                        detail: try c.decodeIfPresent(String.self, forKey: .detail)))
        case "note":
            let source = (try c.decodeIfPresent(String.self, forKey: .source))
                .flatMap(TranscriptNoteSource.init(rawValue:)) ?? .other
            kind = .note(TranscriptNote(
                source: source,
                title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                from: try c.decodeIfPresent(String.self, forKey: .from),
                body: try c.decodeIfPresent(String.self, forKey: .body) ?? "",
                // A new role or malformed line falls back to the cleaned note body.
                voiceLines: try? c.decode([TranscriptVoiceLine].self, forKey: .voiceLines)))
        case "plan":
            kind = .plan(try c.decodeIfPresent([TranscriptPlanItem].self, forKey: .items) ?? [])
        case "ask":
            kind = .ask(TranscriptAsk(
                questions: try c.decodeIfPresent([TranscriptQuestion].self, forKey: .questions) ?? [],
                answer: try c.decodeIfPresent([String].self, forKey: .answer)))
        case "turn_end":
            let status = (try c.decodeIfPresent(String.self, forKey: .status))
                .flatMap(TranscriptTurnEndStatus.init(rawValue:)) ?? .done
            kind = .turnEnd(status: status, error: try c.decodeIfPresent(String.self, forKey: .error))
        case "summary":
            kind = .summary(text: try text())
        default:
            kind = .unknown(kindName)
        }
    }
}

/// The newest ask with no answer yet (`pending_ask`).
public struct TranscriptPendingAsk: Decodable, Sendable, Equatable {
    public let id: String
    public let questions: [TranscriptQuestion]
    /// Single question, single-select, at least one option, and this caller may answer
    /// (false for guests): only then can the chat's buttons answer it.
    public let answerable: Bool

    public init(id: String, questions: [TranscriptQuestion], answerable: Bool) {
        self.id = id
        self.questions = questions
        self.answerable = answerable
    }

    enum CodingKeys: String, CodingKey { case id, questions, answerable }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        questions = try c.decodeIfPresent([TranscriptQuestion].self, forKey: .questions) ?? []
        answerable = try c.decodeIfPresent(Bool.self, forKey: .answerable) ?? false
    }
}

/// What omp is doing right now, from its newest running step.
public struct TranscriptWorking: Decodable, Sendable, Equatable {
    public let intent: String
    public let tool: String
    public let sinceMs: UInt64

    public init(intent: String, tool: String, sinceMs: UInt64) {
        self.intent = intent
        self.tool = tool
        self.sinceMs = sinceMs
    }

    enum CodingKeys: String, CodingKey {
        case intent, tool
        case sinceMs = "since_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? ""
        intent = try c.decodeIfPresent(String.self, forKey: .intent) ?? tool
        sinceMs = try c.decodeIfPresent(UInt64.self, forKey: .sinceMs) ?? 0
    }
}

public enum TranscriptSubagentStatus: String, Sendable, Equatable {
    case running, completed, failed, aborted, unknown

    public var isRunning: Bool { self == .running }
}

/// A subagent the agent spawned with omp's `task` tool, as the page's live metadata: every
/// one still running, plus those that finished since the newest prompt.
public struct TranscriptSubagent: Decodable, Sendable, Equatable, Identifiable {
    /// omp's agent (job) id, e.g. `AppHeadReview`.
    public let id: String
    /// The agent type, e.g. `reviewer`; may be empty.
    public let agent: String
    /// omp's progress description, else the spawn's name.
    public let label: String?
    /// The start of the assignment (owner only).
    public let task: String?
    public let status: TranscriptSubagentStatus
    public let startedMs: UInt64
    public let finishedMs: UInt64?
    public let durationMs: UInt64?
    /// The intent of the subagent's newest tool call, and when it started.
    public let lastIntent: String?
    public let lastMs: UInt64?
    /// The subagent's own conversation can be paged (`agent.transcript` with `subagent`).
    public let hasTranscript: Bool

    public init(id: String, agent: String = "", label: String? = nil, task: String? = nil,
                status: TranscriptSubagentStatus, startedMs: UInt64, finishedMs: UInt64? = nil,
                durationMs: UInt64? = nil, lastIntent: String? = nil, lastMs: UInt64? = nil,
                hasTranscript: Bool = false) {
        self.id = id
        self.agent = agent
        self.label = label
        self.task = task
        self.status = status
        self.startedMs = startedMs
        self.finishedMs = finishedMs
        self.durationMs = durationMs
        self.lastIntent = lastIntent
        self.lastMs = lastMs
        self.hasTranscript = hasTranscript
    }

    enum CodingKeys: String, CodingKey {
        case id, agent, label, task, status
        case startedMs = "started_ms"
        case finishedMs = "finished_ms"
        case durationMs = "duration_ms"
        case lastIntent = "last_intent"
        case lastMs = "last_ms"
        case hasTranscript = "has_transcript"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  agent: try c.decodeIfPresent(String.self, forKey: .agent) ?? "",
                  label: try c.decodeIfPresent(String.self, forKey: .label),
                  task: try c.decodeIfPresent(String.self, forKey: .task),
                  status: try c.decodeIfPresent(String.self, forKey: .status)
                    .flatMap(TranscriptSubagentStatus.init(rawValue:)) ?? .unknown,
                  startedMs: try c.decodeIfPresent(UInt64.self, forKey: .startedMs) ?? 0,
                  finishedMs: try c.decodeIfPresent(UInt64.self, forKey: .finishedMs),
                  durationMs: try c.decodeIfPresent(UInt64.self, forKey: .durationMs),
                  lastIntent: try c.decodeIfPresent(String.self, forKey: .lastIntent),
                  lastMs: try c.decodeIfPresent(UInt64.self, forKey: .lastMs),
                  hasTranscript: try c.decodeIfPresent(Bool.self, forKey: .hasTranscript) ?? false)
    }
}

/// Result of `agent.transcript` (`type: "agent_transcript"`), entries oldest first.
public struct AgentTranscriptPage: Decodable, Sendable, Equatable {
    public let agent: String?
    public let paneID: String?
    public let sessionID: String?
    public let entries: [TranscriptEntry]
    /// Cursor for the next older page; nil once the page reached the first turn.
    public let before: String?
    /// Pass back as `after` to fetch what was appended since this page.
    public let after: String?
    public let pendingAsk: TranscriptPendingAsk?
    public let working: TranscriptWorking?
    public let model: TranscriptModel?
    public let plan: [TranscriptPlanItem]?
    public let recap: TranscriptRecap?
    /// The subagents omp's `task` tool spawned (running, and finished this turn); nil when none.
    public let subagents: [TranscriptSubagent]?
    /// On an `after` page: the ids of the entries re-sent from before the cursor (origin-mark
    /// replays and changed steps); every other entry was appended since.
    public let resent: [String]?
    /// The machine's clock when herdr read the page (unix ms), the one `ts_ms` is on; nil from
    /// an older herdr.
    public let nowUnixMs: UInt64?

    public init(agent: String? = nil, paneID: String? = nil, sessionID: String? = nil,
                entries: [TranscriptEntry], before: String? = nil, after: String? = nil,
                pendingAsk: TranscriptPendingAsk? = nil, working: TranscriptWorking? = nil,
                model: TranscriptModel? = nil, plan: [TranscriptPlanItem]? = nil,
                recap: TranscriptRecap? = nil, subagents: [TranscriptSubagent]? = nil,
                resent: [String]? = nil, nowUnixMs: UInt64? = nil) {
        self.agent = agent
        self.paneID = paneID
        self.sessionID = sessionID
        self.entries = entries
        self.before = before
        self.after = after
        self.pendingAsk = pendingAsk
        self.working = working
        self.model = model
        self.plan = plan
        self.recap = recap
        self.subagents = subagents
        self.resent = resent
        self.nowUnixMs = nowUnixMs
    }

    enum CodingKeys: String, CodingKey {
        case agent, entries, before, after, working, model, plan, recap, subagents, resent
        case paneID = "pane_id"
        case sessionID = "session_id"
        case pendingAsk = "pending_ask"
        case nowUnixMs = "now_unix_ms"
    }
}

/// Why `agent.transcript` produced no page.
public enum AgentTranscriptError: Error, Equatable, Sendable {
    case agentNotFound
    /// Not an omp agent, or herdr knows no session file for it; the Terminal view stays.
    case unsupported
    /// The session file is missing or unreadable right now.
    case unavailable
    /// The cursor is unknown to the server; restart from the newest page.
    case cursorExpired
    /// `subagent` names no subagent conversation of this agent (or the reader is a guest).
    case subagentNotFound
}

/// Result of `agent.answer`. `sentUnconfirmed`: the keys reached omp's question UI but
/// herdr could not see the selection land; the next transcript refresh tells.
public enum AgentAnswerStatus: String, Decodable, Sendable, Equatable {
    case answered
    case sentUnconfirmed = "sent_unconfirmed"
}

struct AgentAnswerResult: Decodable {
    let status: AgentAnswerStatus
}

extension APIError {
    /// `agent.answer` could not drive omp's question UI (an older omp, or the selector is not
    /// on screen); the person can still answer by hand in the Terminal view.
    public var asksForTerminalAnswer: Bool {
        code == "ask_unsupported" || code == "ask_ui_not_found"
    }
}

/// Which agent kinds can open in the Chat view, given the server's capabilities. omp, Claude
/// Code and Codex need `agent_transcript`; Antigravity CLI (`agy`) also needs `transcript_agy`
/// (upstream #880), so agy panes stay terminal-only until the herdr serving it is deployed.
public enum AgentChatSupport {
    /// The agents whose session herdr reads: omp, Claude Code and Codex.
    public static func hasChat(_ agentKind: String?) -> Bool { isKind(agentKind, of: ["omp", "claude", "codex"]) }

    public static func isAgy(_ agentKind: String?) -> Bool { isKind(agentKind, of: ["agy"]) }

    /// May open in Chat once the server's capabilities are known.
    public static func maySupportChat(_ agentKind: String?) -> Bool { hasChat(agentKind) || isAgy(agentKind) }

    public static func supportsChat(_ agentKind: String?, transcriptCapable: Bool, agyCapable: Bool) -> Bool {
        transcriptCapable && (hasChat(agentKind) || (agyCapable && isAgy(agentKind)))
    }

    /// Gaps between transcript retries while Chat is refused with `transcript_unsupported`,
    /// in seconds; the last repeats (upstream #604/#882).
    public static let recoveryDelays: [UInt64] = [1, 2, 4, 8, 15, 30, 60]

    /// A chat-capable agent was refused with `transcript_unsupported`, which a fresh agent gets
    /// until its session file or agy conversation DB exists: the page keeps asking, so Chat
    /// appears without reopening it.
    public static func needsRecovery(_ agentKind: String?, transcriptCapable: Bool, agyCapable: Bool,
                                     unsupported: Bool) -> Bool {
        unsupported && supportsChat(agentKind, transcriptCapable: transcriptCapable, agyCapable: agyCapable)
    }

    private static func isKind(_ agentKind: String?, of kinds: [String]) -> Bool {
        guard let kind = agentKind?.lowercased() else { return false }
        return kinds.contains { kind == $0 || kind.hasPrefix($0 + " ") || kind.hasPrefix($0 + "-") }
    }
}
