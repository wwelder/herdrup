import HerdrKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// An image the owner attaches to a card: a message, an answer or a new card. Kept as PNG or
/// JPEG bytes within what herdr takes (`FeedImage.maxBytes`), with a thumbnail to show.
struct FeedAttachment: Identifiable, Equatable {
    let id = UUID()
    let data: Data
    let name: String
    let thumbnail: UIImage

    /// Herdr's limit per card or message.
    static let maxCount = FeedImage.maxPerCard

    /// The image as herdr lists it once kept.
    var listed: FeedImage {
        FeedImage(sha256: AgentAvatarImage.sha256(of: data), mime: name.hasSuffix(".png") ? "image/png" : "image/jpeg",
                  size: UInt64(data.count), name: name)
    }

    /// The bytes as they are when they are a PNG or JPEG herdr takes; otherwise (HEIC, a
    /// screenshot too large) re-encoded as JPEG, smaller until it fits. Nil for no image.
    static func make(_ data: Data, name: String) -> FeedAttachment? {
        guard let image = UIImage(data: data), image.size.width > 0 else { return nil }
        let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
        let isJPEG = data.starts(with: [0xFF, 0xD8, 0xFF])
        var bytes: Data? = (isPNG || isJPEG) && data.count <= Int(FeedImage.maxBytes) ? data : nil
        // Re-encoding starts from a picture of at most 4096 px, decoded at that size (a 48 MP
        // photo is never drawn whole), and shrinks at scale 1, not the screen's.
        var picture = bytes != nil ? image : downsampled(data, to: 4096) ?? image
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        while bytes == nil {
            if let jpeg = picture.jpegData(compressionQuality: 0.8), jpeg.count <= Int(FeedImage.maxBytes) {
                bytes = jpeg
            } else {
                let size = CGSize(width: picture.size.width * 0.7, height: picture.size.height * 0.7)
                guard size.width >= 64 else { return nil }
                picture = UIGraphicsImageRenderer(size: size, format: format).image { _ in picture.draw(in: CGRect(origin: .zero, size: size)) }
            }
        }
        let ext = bytes!.starts(with: [0x89, 0x50]) ? "png" : "jpg"
        let base = (name as NSString).deletingPathExtension
        let thumb = image.preparingThumbnail(of: CGSize(width: 160, height: 160 * image.size.height / image.size.width)) ?? image
        return FeedAttachment(data: bytes!, name: (base.isEmpty ? "image" : base) + "." + ext, thumbnail: thumb)
    }

    private static func downsampled(_ data: Data, to pixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: pixels,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image, scale: 1, orientation: .up)
    }
}

/// Images attached to one message, and how many are still loading: nothing is sent while one is.
struct FeedAttached {
    var images: [FeedAttachment] = []
    var loading = 0
    var ready: Bool { loading == 0 }
}

/// What the owner is writing about one card as it reads now (`FeedDrafts.Key`), so
/// that paging, switching between deciding and discussing, or a card rewritten under its id
/// never moves it to another question.
struct FeedDraft {
    var text = ""
    /// The reply to the card (the decide bar).
    var answer = ""
    /// Images attached to a discussion message.
    var images = FeedAttached()
    /// Images attached to the answer (the decide bar).
    var answerImages = FeedAttached()
    /// A message is on its way: not sent again meanwhile.
    var sending = false
}

/// One card's draft, observed only by the bar that edits it: a keystroke redraws that bar,
/// not the card above it.
final class FeedDraftBox: ObservableObject {
    @Published var draft = FeedDraft()

    /// An answer went: only what went is cleared. What was written or attached meanwhile stays.
    func answered(typed: String, images: [FeedAttachment]) {
        if draft.answer == typed { draft.answer = "" }
        let sent = Set(images.map(\.id))
        draft.answerImages.images.removeAll { sent.contains($0.id) }
    }
}

/// Every waiting card's draft, shared by its card in the timeline and its own page: a reply
/// begun on one goes on in the other. Not observed: a keystroke redraws the bar that observes
/// its draft, never the card above it (its markdown, history and images).
@MainActor
final class FeedDrafts {
    static let shared = FeedDrafts()

    /// A draft is for one card as it reads, over one connection: a card rewritten under its id
    /// (no generation) is another question, and a saved machine edited in place (its id stays)
    /// is another machine. Both start with an empty draft.
    private struct Key: Hashable {
        let connection: String?
        let asking: FeedAsking
        let shown: [[UInt8]]

        @MainActor init(_ entry: FeedEntry) {
            connection = SavedHostsStore.shared.hosts.first { $0.id.uuidString == entry.machine }?.connectionKey
            (asking, shown) = (entry.asking, entry.shown)
        }
    }
    /// A draft whose card no longer waits is let go (`keep`): it lives on only in the page or
    /// the send that still holds it.
    private struct Held {
        var kept: FeedDraftBox?
        weak var box: FeedDraftBox?
    }
    private var boxes: [Key: Held] = [:]

    /// The draft of this card as it reads now, alone.
    func box(_ entry: FeedEntry) -> FeedDraftBox {
        let key = Key(entry)
        if let box = boxes[key]?.box { return box }
        let box = FeedDraftBox()
        boxes[key] = Held(kept: box, box: box)
        return box
    }

    /// The feed was read: only what still waits for the owner keeps its draft.
    func keep(_ waiting: [FeedEntry]) {
        guard !boxes.isEmpty else { return }
        let live = Set(waiting.map(Key.init))
        for (key, held) in boxes {
            boxes[key]?.kept = live.contains(key) ? held.box : nil
        }
        boxes = boxes.filter { $0.value.box != nil }
    }
}

/// The thumbnails of what is attached, each with a remove button.
struct FeedAttachmentStrip: View {
    @Binding var images: [FeedAttachment]

    var body: some View {
        if !images.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images) { image in
                        Image(uiImage: image.thumbnail)
                            .resizable().scaledToFill()
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(alignment: .topTrailing) {
                                Button { images.removeAll { $0.id == image.id } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 18))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 6, y: -6)
                                .accessibilityLabel("Remove image")
                            }
                    }
                }
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
            .accessibilityIdentifier("feed-attachments")
        }
    }
}

/// Attach images: Photos, Files, Paste (and ⌘V on a keyboard, when what is copied is an
/// image). At most `FeedAttachment.maxCount`.
struct FeedAttachButton: View {
    @Binding var attached: FeedAttached
    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var problem: String?

    private var room: Int { FeedAttachment.maxCount - attached.images.count - attached.loading }

    var body: some View {
        HStack(spacing: 2) {
            Menu {
                PhotosPicker(selection: $picked, maxSelectionCount: max(room, 1), matching: .images) {
                    Label("Photos", systemImage: "photo.on.rectangle")
                }
                Button { importing = true } label: { Label("Files", systemImage: "folder") }
            } label: {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(room > 0 ? Palette.textDim : Palette.textFaint)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .disabled(room <= 0)
            .accessibilityLabel("Attach image")
            .accessibilityIdentifier("feed-attach")
            PasteButton(supportedContentTypes: [.image]) { providers in
                Task { await add(providers) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .disabled(room <= 0)
            // ⌘V with an image copied (a text field takes a copied text first).
            Button { Task { await add(UIPasteboard.general.itemProviders) } } label: { EmptyView() }
                .keyboardShortcut("v", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .disabled(room <= 0 || !UIPasteboard.general.hasImages)
                .accessibilityHidden(true)
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            let items = Array(items.prefix(room))
            let attached = $attached   // this card's, wherever the owner is when it loads
            attached.wrappedValue.loading += items.count
            Task {
                for item in items {
                    let data = try? await item.loadTransferable(type: Data.self)
                    attached.wrappedValue.loading -= 1
                    append(data, name: "photo", to: attached)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls.prefix(room) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                append(try? Data(contentsOf: url), name: url.lastPathComponent, to: $attached)
            }
        }
        .alert("Couldn't attach", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: problem ?? "") }
    }

    private func add(_ providers: [NSItemProvider]) async {
        let images = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }.prefix(room)
        let attached = $attached
        attached.wrappedValue.loading += images.count
        for provider in images {
            let data: Data? = await withCheckedContinuation { done in
                _ = provider.loadDataRepresentation(for: .image) { data, _ in done.resume(returning: data) }
            }
            attached.wrappedValue.loading -= 1
            append(data, name: provider.suggestedName ?? "pasted", to: attached)
        }
    }

    private func append(_ data: Data?, name: String, to attached: Binding<FeedAttached>) {
        guard let data else {
            problem = "An image could not be loaded, so it was not attached."
            return
        }
        guard attached.wrappedValue.images.count < FeedAttachment.maxCount else { return }
        if let image = FeedAttachment.make(data, name: name) {
            attached.wrappedValue.images.append(image)
        } else {
            problem = "That isn't an image this device can attach."
        }
    }
}

/// The in-card discussion box: say something to the card's agent without deciding it (on an
/// open card), or follow up on one answered or done. Never an answer; the card stays where it is.
struct FeedDiscussBar: View {
    let entry: FeedEntry
    @ObservedObject private var store = FeedStore.shared
    /// This card's draft alone, so whatever finishes after paging lands here.
    @ObservedObject var box: FeedDraftBox
    @FocusState private var typing: Bool
    private var draft: FeedDraft { box.draft }

    var body: some View {
        let note = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let open = entry.isPending()
        VStack(alignment: .leading, spacing: 6) {
            Label(open ? "讨论 · 不作决定" : "继续补充 · Follow up", systemImage: "bubble.left.and.text.bubble.right")
                .font(Typography.app(12, .semibold))
                .foregroundStyle(Palette.brand)
            FeedAttachmentStrip(images: $box.draft.images.images)
            HStack(alignment: .bottom, spacing: 6) {
                FeedAttachButton(attached: $box.draft.images)
                TextField(open ? "问 agent（不会作为你的决定）" : "继续补充 / Follow up…", text: $box.draft.text, axis: .vertical)
                    .lineLimit(1...6)
                    .font(Typography.app(16))
                    .foregroundStyle(Palette.text)
                    .focused($typing)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Palette.brand.opacity(0.5)))
                    .accessibilityIdentifier("feed-discuss-field")
                Button {
                    let (typed, images) = (draft.text, draft.images.images)
                    // The draft's own state, not the bar's: paging away and back, or switching
                    // to Decide and back, can't send it twice.
                    let box = box
                    box.draft.sending = true
                    Task {
                        if await store.discuss(entry, text: typed.trimmingCharacters(in: .whitespacesAndNewlines), images: images) {
                            // Only what went: what was written or attached meanwhile stays.
                            if box.draft.text == typed { box.draft.text = "" }
                            let sent = Set(images.map(\.id))
                            box.draft.images.images.removeAll { sent.contains($0.id) }
                        }
                        box.draft.sending = false
                    }
                } label: {
                    Image(systemName: draft.sending ? "ellipsis" : "paperplane.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Palette.ground)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(note.isEmpty ? Palette.textFaint : Palette.brand))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(note.isEmpty || draft.sending || !draft.images.ready)
                .accessibilityLabel(open ? "Send to the agent" : "Send follow-up")
                .accessibilityIdentifier("feed-discuss-send")
            }
        }
    }
}

/// "+ New card": the owner asks a source to take something on, like opening a ticket
/// (`feed.create`). The source answers with a card of its own, whose whole life stays on it.
struct FeedCreateSheet: View {
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var bodyText = ""
    @State private var source = ""
    /// The machine it goes to (`SavedHost.id.uuidString`): a source is a publisher on one machine.
    @State private var machine: String? = FeedStore.shared.createHosts.first?.id
    @State private var images = FeedAttached()
    @State private var sending = false

    var body: some View {
        let options = store.sources(on: machine)
        let ready = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !sending && images.ready
            && options.contains(source)
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                        .accessibilityIdentifier("feed-create-title")
                    TextField("What should happen?", text: $bodyText, axis: .vertical)
                        .lineLimit(4...12)
                        .accessibilityIdentifier("feed-create-body")
                }
                Section("For") {
                    if store.createHosts.count > 1 {
                        Picker("Machine", selection: $machine) {
                            ForEach(store.createHosts) { Text(verbatim: $0.label).tag(Optional($0.id)) }
                        }
                    }
                    Picker("Source", selection: $source) {
                        ForEach(options, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .accessibilityIdentifier("feed-create-source")
                }
                Section("Images") {
                    FeedAttachmentStrip(images: $images.images)
                    FeedAttachButton(attached: $images)
                }
            }
            .navigationTitle("New card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Once sent it goes on to the machine: no Cancel that would only look like one.
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sending ? "Sending…" : "Create") {
                        guard let machine else { return }
                        sending = true
                        Task {
                            let made = await store.create(on: machine, source: source,
                                                          title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                          body: bodyText.trimmingCharacters(in: .whitespacesAndNewlines),
                                                          images: images.images)
                            sending = false
                            if made { dismiss() }
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!ready)
                    .accessibilityIdentifier("feed-create-send")
                }
            }
            .interactiveDismissDisabled(sending)
            // The machine picked is one that still takes requests, the source one it serves:
            // `fleet` where there is one, as the orchestrator that takes most.
            .onChange(of: store.createHosts.map(\.id), initial: true) { _, hosts in
                if machine.map(hosts.contains) != true { machine = hosts.first }
            }
            .onChange(of: options, initial: true) { _, options in
                if !options.contains(source) { source = options.contains("fleet") ? "fleet" : options.first ?? "" }
            }
            .alert(Text(verbatim: store.failure?.title ?? ""),
                   isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(verbatim: store.failure?.message ?? "") }
        }
    }
}
