import Foundation

/// The file a dragged or pasted item names by `public.file-url`. The composer asks for it
/// two ways at once, inside the drop's callback (a drag's item is readable only then): as a
/// URL object, which can answer with a web link offered beside the file, and as the exact
/// type's data. The first file url either answer carries is staged; the item fails only once
/// both answered without one. Answers arrive on any queue.
public final class FileURLItem: @unchecked Sendable {
    public enum Outcome: Equatable {
        /// This answer is the first file url: stage it, inside the answer's callback.
        case stage(URL)
        /// Every request answered and none named a file.
        case failed
        /// Nothing to do: another answer is still out, or one already staged.
        case wait
    }

    private let lock = NSLock()
    private let requests: Int
    private var answered = 0
    private var staged = false

    public init(requests: Int = 2) { self.requests = requests }

    public func offer(_ url: URL?) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        answered += 1
        if let url, url.isFileURL, !staged {
            staged = true
            return .stage(url)
        }
        return answered == requests && !staged ? .failed : .wait
    }

    /// The url of a `public.file-url` representation, nil unless it names a file. A pasteboard
    /// keeps a url as a property list, [its string, its base] (the string may be relative to
    /// the base); elsewhere the data is the url's own bytes.
    public static func url(from data: Data) -> URL? {
        let url: URL?
        if let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
           let string = list.first as? String {
            let base = (list.dropFirst().first as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            url = URL(string: string, relativeTo: base)
        } else {
            url = String(data: data, encoding: .utf8).flatMap { URL(string: $0) }
        }
        return url.map(\.absoluteURL).flatMap { $0.isFileURL ? $0 : nil }
    }
}
