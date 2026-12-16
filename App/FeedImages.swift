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
    @State private var viewing: URL?

    var body: some View {
        if let images = entry.images, !images.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images, id: \.sha256) { image in
                        FeedImageThumb(entry: entry, image: image, height: height,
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
    let onOpen: ((URL) -> Void)?
    @State private var state: Loading = .loading

    enum Loading {
        case loading
        case shown(UIImage, Data)
        case failed(String)
    }

    var body: some View {
        content
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairlineQuiet))
            .accessibilityLabel(Text(verbatim: image.name.isEmpty ? "Image" : image.name))
            .accessibilityIdentifier("feed-image-\(image.sha256.prefix(12))")
            .task(id: image.sha256) { state = await FeedImageLoader.load(image, for: entry) }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .loading:
            Palette.surface
                .frame(width: height * 1.4)
                .overlay(ProgressView())
        case .shown(let picture, let data):
            let thumb = Image(uiImage: picture).resizable().scaledToFill()
                .frame(width: min(max(height * picture.size.width / max(picture.size.height, 1), height * 0.6), height * 2.4))
            if let onOpen {
                Button { if let url = FeedImageLoader.previewFile(data, image) { onOpen(url) } } label: { thumb }
                    .buttonStyle(.plain)
            } else {
                thumb
            }
        case .failed(let note):
            Text(verbatim: note)
                .font(Typography.app(12))
                .foregroundStyle(Palette.textFaint)
                .multilineTextAlignment(.center)
                .padding(8)
                .frame(width: height * 2)
                .frame(maxHeight: .infinity)
                .background(Palette.surface)
        }
    }
}

enum FeedImageLoader {
    /// Content-addressed and checked against the hash on every read: the avatar cache's rules.
    static let cache = AgentAvatarImageCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("feed-images", isDirectory: true))

    @MainActor
    static func load(_ image: FeedImage, for entry: FeedEntry) async -> FeedImageThumb.Loading {
        let machine = FeedStore.shared.machineLabel(entry) ?? "its machine"
        // Reading and hashing up to 5 MiB stays off the main thread.
        var data = await Task.detached { cache.data(for: image.sha256) }.value
        if data == nil {
            guard let client = FleetClients.shared.feedClient(forMachine: entry.machine) else {
                return .failed("\(machine) is not saved on this device")
            }
            do {
                let fetched = try await client.feedImage(image, of: entry)
                await Task.detached { cache.store(fetched, sha256: image.sha256) }.value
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
        let picture = await full.byPreparingThumbnail(ofSize: size) ?? full
        return .shown(picture, data)
    }

    /// The image as a file Quick Look can open: it tells a type by the extension.
    static func previewFile(_ data: Data, _ image: FeedImage) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("feed-images", isDirectory: true)
        let url = folder.appendingPathComponent("\(image.sha256).\(image.fileExtension)")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try? data.write(to: url, options: [.atomic])) == nil ? nil : url
    }
}
