import SwiftUI
import WidgetKit

/// The home-screen widget, small (2x2) and medium (4x2): host APM, Feed cards waiting for
/// the owner, and every account's usage, one row per provider with a small cell per account,
/// plus the reset of the account nearest its limit. A tap opens the Feed.
///
/// It shows the last `WidgetSnapshot` the app or the notification service saved; a widget
/// cannot reach the machine itself. Both reload the timeline when they save.
struct HerdWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HerdWidget", provider: Provider()) { entry in
            HerdWidgetView(snapshot: entry.snapshot, now: entry.date)
                .containerBackground(for: .widget) { WidgetPalette.cardGradient }
        }
        .configurationDisplayName("Herd")
        .description("APM, cards waiting for you, and every account's usage.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }

    struct Entry: TimelineEntry {
        let date: Date
        let snapshot: WidgetSnapshot?
    }

    struct Provider: TimelineProvider {
        func placeholder(in context: Context) -> Entry { Entry(date: .now, snapshot: .sample) }

        func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
            completion(Entry(date: .now, snapshot: context.isPreview ? .sample : WidgetSnapshot.load()))
        }

        /// The app and the notification service reload it when the numbers move; the
        /// quarter-hour refresh only keeps the time to each reset current.
        func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
            completion(Timeline(entries: [Entry(date: .now, snapshot: WidgetSnapshot.load())],
                                policy: .after(.now.addingTimeInterval(15 * 60))))
        }
    }
}

private struct HerdWidgetView: View {
    let snapshot: WidgetSnapshot?
    let now: Date
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if let snapshot {
                if family == .systemMedium {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Metric(label: "APM", value: snapshot.apmText, color: WidgetPalette.text)
                            Metric(label: "Cards", value: snapshot.pendingCards.map(String.init),
                                   color: cardsColor(snapshot))
                        }
                        .frame(width: 78, alignment: .leading)
                        Usage(snapshot: snapshot, now: now, wide: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .top) {
                            Metric(label: "APM", value: snapshot.apmText, color: WidgetPalette.text, size: 22)
                            Spacer(minLength: 4)
                            Metric(label: "Cards", value: snapshot.pendingCards.map(String.init),
                                   color: cardsColor(snapshot), size: 22)
                        }
                        Usage(snapshot: snapshot, now: now, wide: false)
                    }
                }
            } else {
                Text("Open herdrup to connect a machine.")
                    .font(WidgetFont.geist(13))
                    .foregroundStyle(WidgetPalette.textDim)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(snapshot?.tapURL ?? AgentActivityDeepLink.feedURL(card: nil))
    }

    private func cardsColor(_ snapshot: WidgetSnapshot) -> Color {
        (snapshot.pendingCards ?? 0) > 0 ? WidgetPalette.waiting : WidgetPalette.textFaint
    }
}

/// A small label over a large number.
private struct Metric: View {
    let label: String
    let value: String?
    let color: Color
    var size: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(WidgetFont.plexMedium(10)).foregroundStyle(WidgetPalette.textFaint)
            Text(value ?? "–").font(WidgetFont.plexSemiBold(size)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.6)
        }
    }
}

/// One row per provider, each account a small cell (initials, percent used, a thin bar), then
/// the reset of the account nearest its limit: the only reset worth the space.
private struct Usage: View {
    let snapshot: WidgetSnapshot
    let now: Date
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: wide ? 7 : 5) {
            ForEach(snapshot.usageByProvider, id: \.provider) { row in
                HStack(alignment: .top, spacing: wide ? 8 : 5) {
                    Text(wide ? row.accounts[0].providerTitle : row.accounts[0].providerTag)
                        .font(WidgetFont.geist(wide ? 11 : 9)).foregroundStyle(WidgetPalette.textFaint)
                        .lineLimit(1)
                        .frame(width: wide ? 44 : 20, alignment: .leading)
                    // ponytail: three cells fit a row; a fourth account of one provider is cut.
                    ForEach(Array(row.accounts.prefix(3).enumerated()), id: \.offset) { _, account in
                        Cell(usage: account, wide: wide)
                    }
                }
            }
            if let nearest = snapshot.nearestLimit, let reset = nearest.resetText(now: now) {
                (Text("\(wide ? nearest.providerTitle : nearest.providerTag) \(nearest.shortName)")
                    + Text(" resets \(reset)").foregroundColor(WidgetPalette.textFaint))
                    .font(WidgetFont.plex(wide ? 10 : 9)).foregroundStyle(WidgetPalette.textDim)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct Cell: View {
    let usage: WidgetSnapshot.Usage
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(usage.shortName).font(WidgetFont.geist(wide ? 11 : 9)).foregroundStyle(WidgetPalette.textDim)
                    .lineLimit(1)
                Text("\(Int(usage.usedPercent.rounded()))%").font(WidgetFont.plexMedium(wide ? 12 : 10))
                    .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.7)
            }
            ZStack(alignment: .leading) {
                Capsule().fill(WidgetPalette.textFaint.opacity(0.3))
                Capsule().fill(tint).frame(width: width * min(max(usage.usedPercent, 0), 100) / 100)
            }
            .frame(width: width, height: 2)
        }
        .frame(width: width, alignment: .leading)
    }

    private var width: CGFloat { wide ? 46 : 32 }

    private var tint: Color {
        usage.usedPercent >= 85 ? WidgetPalette.died
            : usage.usedPercent >= 65 ? WidgetPalette.waiting : WidgetPalette.working
    }
}

private extension WidgetSnapshot {
    static let sample = WidgetSnapshot(
        apm: 14.6,
        usage: [.init(provider: "claude", name: "Claude qi", remainingPercent: 58, window: "weekly",
                      resetsAt: .now.addingTimeInterval(3 * 86_400)),
                .init(provider: "claude", name: "Claude sd", remainingPercent: 85, window: "weekly",
                      resetsAt: .now.addingTimeInterval(4 * 86_400)),
                .init(provider: "claude", name: "Claude bo", remainingPercent: 99, window: "weekly",
                      resetsAt: .now.addingTimeInterval(6 * 86_400)),
                .init(provider: "codex", name: "Codex qi", remainingPercent: 67, window: "weekly",
                      resetsAt: .now.addingTimeInterval(3 * 86_400)),
                .init(provider: "codex", name: "Codex dd", remainingPercent: 96, window: "weekly",
                      resetsAt: .now.addingTimeInterval(4 * 86_400)),
                .init(provider: "agy", name: "agy qi", remainingPercent: 93, window: "gemini 5h",
                      resetsAt: .now.addingTimeInterval(4 * 3600))],
        pendingCards: 3, updatedAt: .now)
}
