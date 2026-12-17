import Foundation

/// The file a dragged or pasted item names by `public.file-url`. The composer asks for it
/// two ways at once, inside the drop's callback (a drag's item is readable only then): as a
/// URL object, which can answer with a web link offered beside the file, and as the exact
/// type's data. Each answer naming a file is STAGED inside its own callback (the url may be
/// readable only there) until one staging succeeds; `done` is called once, with the first
/// success, or once every request answered, with a failure (nil when none named a file): the
/// last one that says why (`informative`: a folder, a file not downloaded yet), else the last.
/// Answers arrive on any queue; one stages at a time.
public final class FileURLItem<Staged>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: Int
    private var finished = false
    private var lastFailure: Staged?
    private let succeeded: (Staged) -> Bool
    private let informative: (Staged) -> Bool
    private let done: (Staged?) -> Void

    public init(requests: Int = 2, succeeded: @escaping (Staged) -> Bool,
                informative: @escaping (Staged) -> Bool = { _ in false }, done: @escaping (Staged?) -> Void) {
        waiting = requests
        self.succeeded = succeeded
        self.informative = informative
        self.done = done
    }

    /// One request's answer: `stage` runs on its file url unless an earlier answer succeeded.
    public func offer(_ url: URL?, stage: (URL) -> Staged) {
        lock.lock()
        defer { lock.unlock() }
        waiting -= 1
        guard !finished else { return }
        if let url, url.isFileURL {
            let staged = stage(url)
            if succeeded(staged) {
                finished = true
                done(staged)
                return
            }
            if informative(staged) || !(lastFailure.map(informative) ?? false) { lastFailure = staged }
        }
        if waiting == 0 {
            finished = true
            done(lastFailure)
        }
    }
}

/// A `public.file-url` representation's data.
public enum FileURLData {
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
