import Foundation

/// The cards a machine no longer lists (`feed.older`), read a page at a time and only when the
/// owner asks for them: one reading from the newest on. Cards that leave the listing later are
/// not fitted in; they make the reading out of date (`asOf`), and the next one replaces it whole.
public struct FeedOlder: Sendable {
    public private(set) var entries: [FeedEntry] = []
    public private(set) var messages: [FeedMessage] = []
    /// Where the next page starts; nil before the first and after the last.
    public private(set) var before: String?
    public private(set) var more = true
    /// How often the listing had lost cards when this reading began.
    public let asOf: Int
    /// The connection it is read over, which its pages and their places belong to.
    public let endpoint: String?
    private var broken: [String: String] = [:]
    private var messagesError: String?

    public init(asOf: Int = 0, endpoint: String? = nil) { (self.asOf, self.endpoint) = (asOf, endpoint) }

    /// How many cards it reached, shown or not.
    public var count: Int { entries.count + broken.count }

    /// What could not be shown of it, as the listing's own (`source/id: why`).
    public var unreadable: [String] { broken.values.sorted() + (messagesError.map { ["messages: \($0)"] } ?? []) }

    /// Adds the next page.
    public mutating func add(_ page: HerdrClient.FeedListing, machine: String) {
        drop(Set((page.cards ?? []).map(Self.name)))
        for file in page.cards ?? [] {
            do {
                var entry = try FeedCards.entry(file, machine: machine)
                entry.older = true
                entries.append(entry)
            } catch {
                broken[Self.name(file)] = "\(file.source)/\(file.id): \(file.error ?? "not a JSON card")"
            }
        }
        messagesError = page.messagesError
        let said = Set((page.messages ?? []).map(Self.name))
        messages = messages.filter { !said.contains(Self.name($0)) } + (page.messages ?? [])
        (before, more) = (page.before, page.before != nil)
    }

    /// Forgets the cards a machine lists (again), by `name`, readable or not: what it lists is newer.
    public mutating func drop(_ listed: Set<String>) {
        guard count > 0 else { return }
        entries.removeAll { listed.contains(Self.name($0.source, $0.cardID)) }
        broken = broken.filter { !listed.contains($0.key) }
    }

    /// Names by their bytes, as herdr tells them apart (`FeedThreads.exact`).
    public static func name(_ source: String, _ id: String) -> String { FeedThreads.key(machine: nil, source: source, id: id) }
    public static func name(_ file: FeedCardFile) -> String { name(file.source, file.id) }
    public static func name(_ message: FeedMessage) -> String {
        name(message.source, message.id) + "#" + FeedThreads.exact(message.message)
    }
}
