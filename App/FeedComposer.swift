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

/// What the owner is writing to a card's agent, kept per card so that paging, switching
/// between deciding and discussing, or an image still loading never moves it to another card.
struct FeedDraft {
    var text = ""
    var images: [FeedAttachment] = []
    /// Images attached to the answer (the decide bar).
    var answerImages: [FeedAttachment] = []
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
    @Binding var images: [FeedAttachment]
    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var problem: String?

    private var room: Int { FeedAttachment.maxCount - images.count }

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
            Task {
                for item in items.prefix(room) {
                    if let data = try? await item.loadTransferable(type: Data.self) { append(data, name: "photo") }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls.prefix(room) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) { append(data, name: url.lastPathComponent) }
            }
        }
        .alert("Couldn't attach", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: problem ?? "") }
    }

    private func add(_ providers: [NSItemProvider]) async {
        for provider in providers.prefix(room) where provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let data: Data? = await withCheckedContinuation { done in
                _ = provider.loadDataRepresentation(for: .image) { data, _ in done.resume(returning: data) }
            }
            if let data { append(data, name: provider.suggestedName ?? "pasted") }
        }
    }

    private func append(_ data: Data, name: String) {
        guard images.count < FeedAttachment.maxCount else { return }
        if let image = FeedAttachment.make(data, name: name) {
            images.append(image)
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
    /// This card's draft: a binding to it alone, so whatever finishes after paging lands here.
    @Binding var draft: FeedDraft
    @State private var sending = false
    @FocusState private var typing: Bool

    var body: some View {
        let note = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let open = entry.isPending()
        VStack(alignment: .leading, spacing: 6) {
            Label(open ? "讨论 · 不作决定" : "继续补充 · Follow up", systemImage: "bubble.left.and.text.bubble.right")
                .font(Typography.app(12, .semibold))
                .foregroundStyle(Palette.brand)
            FeedAttachmentStrip(images: $draft.images)
            HStack(alignment: .bottom, spacing: 6) {
                FeedAttachButton(images: $draft.images)
                TextField(open ? "问 agent（不会作为你的决定）" : "继续补充 / Follow up…", text: $draft.text, axis: .vertical)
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
                    sending = true
                    let (typed, images) = (draft.text, draft.images)
                    let draft = $draft
                    Task {
                        if await store.discuss(entry, text: typed.trimmingCharacters(in: .whitespacesAndNewlines), images: images) {
                            // Only what went: what was written or attached meanwhile stays.
                            if draft.wrappedValue.text == typed { draft.wrappedValue.text = "" }
                            let sent = Set(images.map(\.id))
                            draft.wrappedValue.images.removeAll { sent.contains($0.id) }
                        }
                        sending = false
                    }
                } label: {
                    Image(systemName: sending ? "ellipsis" : "paperplane.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Palette.ground)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(note.isEmpty ? Palette.textFaint : Palette.brand))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(note.isEmpty || sending)
                .accessibilityLabel(open ? "Send to the agent" : "Send follow-up")
                .accessibilityIdentifier("feed-discuss-send")
            }
        }
    }
}

/// "+ New card": the owner opens a card like a ticket, for a source's publisher to pick up
/// (`feed.create`). Its whole life then stays on that card.
struct FeedCreateSheet: View {
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var bodyText = ""
    @State private var source = "fleet"
    /// The machine it goes to (`SavedHost.id.uuidString`): a source is a publisher on one machine.
    @State private var machine: String? = FeedStore.shared.createHosts.first?.id.uuidString
    @State private var images: [FeedAttachment] = []
    @State private var sending = false

    /// The orchestrators a card can go to; `fleet` first, the default.
    static let targets = ["fleet", "feature", "sre", "cherry-growth", "safety", "cherry-api", "content", "trading"]

    var body: some View {
        let ready = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !sending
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
                            ForEach(store.createHosts) { Text(verbatim: $0.label).tag(Optional($0.id.uuidString)) }
                        }
                    }
                    Picker("Orchestrator", selection: $source) {
                        ForEach(Self.targets + store.sources(on: machine).filter { !Self.targets.contains($0) }.sorted(), id: \.self) {
                            Text(verbatim: $0).tag($0)
                        }
                    }
                }
                Section("Images") {
                    FeedAttachmentStrip(images: $images)
                    FeedAttachButton(images: $images)
                }
            }
            .navigationTitle("New card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sending ? "Sending…" : "Create") {
                        sending = true
                        Task {
                            let made = await store.create(machine: machine, source: source, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                          body: bodyText, images: images)
                            sending = false
                            if made { dismiss() }
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!ready)
                    .accessibilityIdentifier("feed-create-send")
                }
            }
            .alert(Text(verbatim: store.failure?.title ?? ""),
                   isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(verbatim: store.failure?.message ?? "") }
        }
    }
}
