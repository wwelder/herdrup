import HerdrKit
import SwiftUI
import UIKit

/// A Feed card's images (`FeedImage`) as a row of thumbnails. Each comes from the card's own
/// machine over its saved connection (`HerdrClient.feedImage`), never from the web, and is
/// shown only when its bytes hash to the sha256 the card lists. Kept on disk by that hash
/// (`Caches/feed-images`), so the card still shows them once it is answered and in history,
/// without asking the machine again. With `opensFullSize`, a tap shows the image in Quick
/// Look; in the timeline a tap opens the card instead.
struct FeedImagesRow: View {
    let entry: FeedEntry
    var height: CGFloat = 72
    var opensFullSize = false
    /// Images the owner sent with an answer or a message (in place of the question's), and
    /// the token `feed.image` serves them by.
    var owned: [FeedImage]? = nil
    var token: String? = nil
    /// The message they were sent with: herdr serves them under the card or request it names.
    var message: FeedMessage? = nil
    @State private var viewing: URL?

    var body: some View {
        if let images = owned ?? entry.images, !images.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images, id: \.sha256) { image in
                        FeedImageThumb(entry: entry, image: image, height: height, token: token, message: message,
                                       onOpen: opensFullSize ? { viewing = $0 } : nil)
                    }
                }
            }
            .scrollDisabled(images.count < 2)
            .quickLookPreview($viewing)
        }
    }
}

struct FeedImageThumb: View {
    let entry: FeedEntry
    let image: FeedImage
    let height: CGFloat
    var token: String? = nil
    var message: FeedMessage? = nil
    let onOpen: ((URL) -> Void)?
    @State private var state: Loading

    init(entry: FeedEntry, image: FeedImage, height: CGFloat, token: String? = nil, message: FeedMessage? = nil,
         onOpen: ((URL) -> Void)?) {
        (self.entry, self.image, self.height, self.token, self.message, self.onOpen) = (entry, image, height, token, message, onOpen)
        // Shown before in this run: at once, when its row scrolls back into view.
        _state = State(initialValue: FeedImageLoader.thumbnails.object(forKey: FeedImageLoader.thumbnailKey(image)).map(Loading.shown) ?? .loading)
    }
    /// Bumped by a tap on a failed image: loads it again.
    @State private var attempt = 0

    /// Only the thumbnail is kept: the full bytes are read from the cache when tapped.
    enum Loading {
        case loading
        case shown(UIImage)
        case failed(String)
    }

    var body: some View {
        content
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairlineQuiet))
            .accessibilityLabel(Text(verbatim: image.name.isEmpty ? "Image" : image.name))
            .accessibilityIdentifier("feed-image-\(image.sha256.prefix(12))")
            .task(id: "\(image.sha256)#\(image.size)#\(attempt)") {
                // A tap asks for the whole image again (`attempt`), whatever its thumbnail shows.
                if attempt == 0, case .shown = state { return }
                state = .loading
                state = await FeedImageLoader.load(image, for: entry, token: token, message: message)
            }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .loading:
            Palette.surface
                .frame(width: height * 1.4)
                .overlay(ProgressView())
        case .shown(let picture):
            let thumb = Image(uiImage: picture).resizable().scaledToFill()
                .frame(width: min(max(height * picture.size.width / max(picture.size.height, 1), height * 0.6), height * 2.4))
            if let onOpen {
                Button {
                    // Gone from the cache since: loaded again from its machine.
                    Task {
                        if let url = await FeedImageLoader.previewFile(image) { onOpen(url) } else { attempt += 1 }
                    }
                } label: { thumb }
                    .buttonStyle(.plain)
            } else {
                thumb
            }
        case .failed(let note):
            // A tap tries again: the machine may be back, or its connection found since.
            Button { attempt += 1 } label: {
                Text(verbatim: note)
                    .font(Typography.app(12))
                    .foregroundStyle(Palette.textFaint)
                    .multilineTextAlignment(.center)
                    .padding(8)
                    .frame(width: height * 2)
                    .frame(maxHeight: .infinity)
                    .background(Palette.surface)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Tries again"))
        }
    }
}

enum FeedImageLoader {
    /// Thumbnails made in this run, by sha256 and size: a few screens of them, some 1 MB each.
    static let thumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 60
        return cache
    }()

    static func thumbnailKey(_ image: FeedImage) -> NSString { "\(image.sha256)#\(image.size)" as NSString }

    /// Content-addressed and checked against the hash on every read: the avatar cache's rules.
    static let cache = AgentAvatarImageCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("feed-images", isDirectory: true))

    @MainActor
    static func load(_ image: FeedImage, for entry: FeedEntry, token: String? = nil,
                     message: FeedMessage? = nil) async -> FeedImageThumb.Loading {
        let machine = FeedStore.shared.machineLabel(entry) ?? "its machine"
        // Reading and hashing up to 5 MiB stays off the main thread.
        // A cached copy is the listed size too, so a warm device shows what a cold one would.
        var data = await Task.detached { cache.data(for: image.sha256) }.value
            .flatMap { $0.count == Int(image.size) ? $0 : nil }
        if data == nil {
            guard let client = FleetClients.shared.feedClient(forMachine: entry.machine) else {
                return .failed("\(machine) is not saved on this device")
            }
            do {
                let fetched = try await client.feedImage(image, source: message?.source ?? entry.source,
                                                         id: message?.id ?? entry.questionID, token: token)
                await Task.detached {
                    cache.store(fetched, sha256: image.sha256)
                    trimDisk()
                }.value
                data = fetched
            } catch HerdrClient.FeedImageError.unsupported {
                return .failed("Update herdr on \(machine) to see images")
            } catch HerdrClient.FeedImageError.gone {
                return .failed("Image no longer on \(machine)")
            } catch is CancellationError {
                return .loading
            } catch {
                return .failed("Couldn't load the image")
            }
        }
        // Decoded at thumbnail size off the main thread: a 5 MiB photo is many times that
        // once decoded.
        guard let data, let full = UIImage(data: data), full.size.width > 0, full.size.height > 0 else {
            return .failed("Not an image this device shows")
        }
        let scale = min(1, 600 / max(full.size.width, full.size.height))
        let size = CGSize(width: full.size.width * scale, height: full.size.height * scale)
        // Never the full-size image in a row: a thumbnail or nothing.
        guard let picture = await full.byPreparingThumbnail(ofSize: size) else {
            return .failed("Couldn't show the image")
        }
        thumbnails.setObject(picture, forKey: thumbnailKey(image))
        return .shown(picture)
    }

    /// Images the owner sends from here, kept by their hash so they show at once, without
    /// asking the machine for what this device had.
    static func keep(_ images: [Data]) async {
        await Task.detached {
            for data in images { cache.store(data, sha256: AgentAvatarImage.sha256(of: data)) }
            trimDisk()
        }.value
    }

    /// Keeps the disk cache within `diskLimit`, the least recently written first out. An
    /// image trimmed away is fetched again from its machine when shown.
    nonisolated static func trimDisk(diskLimit: Int = 200 * 1024 * 1024) {
        guard let folder = cache.directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        let sized = files.compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = sized.reduce(0) { $0 + $1.1 }
        for (url, size, _) in sized where total > diskLimit {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    /// The image as a file Quick Look can open (it tells a type by the extension), read from
    /// the cache. One at a time: the one shown before is removed.
    static func previewFile(_ image: FeedImage) async -> URL? {
        await Task.detached { () -> URL? in
            guard let data = cache.data(for: image.sha256), data.count == Int(image.size) else { return nil }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("feed-images", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("\(image.sha256).\(image.fileExtension)")
            return (try? data.write(to: url, options: [.atomic])) == nil ? nil : url
        }.value
    }
}
