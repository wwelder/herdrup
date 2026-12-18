import HerdrKit
import SwiftUI

/// What the owner is writing about one card as it reads now (`FeedReaderView.DraftKey`), so
/// that paging, switching between deciding and discussing, or a card rewritten under its id
/// never moves it to another question.
struct FeedDraft {
    var text = ""
    /// A message is on its way: not sent again meanwhile.
    var sending = false
}

/// The in-card discussion box: say something to the card's agent without deciding it (on an
/// open card), or follow up on one answered or done. Never an answer; the card stays where it is.
struct FeedDiscussBar: View {
    let entry: FeedEntry
    @ObservedObject private var store = FeedStore.shared
    /// This card's draft: a binding to it alone, so whatever finishes after paging lands here.
    @Binding var draft: FeedDraft
    @FocusState private var typing: Bool

    var body: some View {
        let note = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let open = entry.isPending()
        VStack(alignment: .leading, spacing: 6) {
            Label(open ? "讨论 · 不作决定" : "继续补充 · Follow up", systemImage: "bubble.left.and.text.bubble.right")
                .font(Typography.app(12, .semibold))
                .foregroundStyle(Palette.brand)
            HStack(alignment: .bottom, spacing: 6) {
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
                    let typed = draft.text
                    // The draft's own state, not the bar's: paging away and back, or switching
                    // to Decide and back, can't send it twice.
                    let draft = $draft
                    draft.wrappedValue.sending = true
                    Task {
                        // Only what went: what was written meanwhile stays.
                        if await store.discuss(entry, text: typed.trimmingCharacters(in: .whitespacesAndNewlines)),
                           draft.wrappedValue.text == typed {
                            draft.wrappedValue.text = ""
                        }
                        draft.wrappedValue.sending = false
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
                .disabled(note.isEmpty || draft.sending)
                .accessibilityLabel(open ? "Send to the agent" : "Send follow-up")
                .accessibilityIdentifier("feed-discuss-send")
            }
        }
    }
}
