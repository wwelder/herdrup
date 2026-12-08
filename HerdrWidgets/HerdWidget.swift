import SwiftUI
import WidgetKit

/// The home-screen widget, small (2x2) and medium (4x2): host APM, Feed cards waiting for
/// the owner, and every account's usage, one row per provider with a small cell per account
/// (percent used and its own reset). A tap opens the Feed.
///
/// It shows the last `WidgetSnapshot`: the app saves one from every poll while it is open,
/// and each timeline reload fetches a fresh one itself (`WidgetRefresh`). The "updated" time
/// under the numbers says when they were read, amber once they are half an hour old.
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

        /// Every reload reads the machine (`WidgetRefresh`) and asks for the next in 15 min,
        /// the most iOS grants a widget; it decides the real pace from its daily budget. A second
        /// entry turns the "updated" time amber if no reload comes before the numbers go stale.
        func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
            Task {
                let snapshot = await WidgetRefresh.snapshot()
                var entries = [Entry(date: .now, snapshot: snapshot)]
                if let stale = snapshot.map({ $0.updatedAt.addingTimeInterval(WidgetSnapshot.staleAfter) }), stale > .now {
                    entries.append(Entry(date: stale, snapshot: snapshot))
                }
                completion(Timeline(entries: entries, policy: .after(.now.addingTimeInterval(15 * 60))))
            }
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
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 8) {
                            Metric(label: "APM", value: snapshot.apmText, color: WidgetPalette.text)
                            Metric(label: "Cards", value: snapshot.pendingCards.map(String.init),
                                   color: cardsColor(snapshot))
                            Updated(at: snapshot.updatedAt, now: now)
                        }
                        .frame(width: 64, alignment: .leading)
                        Usage(snapshot: snapshot, now: now, wide: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .top) {
                            Metric(label: "APM", value: snapshot.apmText, color: WidgetPalette.text, size: 22)
                            Spacer(minLength: 4)
                            // No row to spare below the usage: the time sits between the two numbers.
                            Updated(at: snapshot.updatedAt, now: now).padding(.top, 2)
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

/// When the numbers were read from the machine: "13:42", amber once stale.
private struct Updated: View {
    let at: Date
    let now: Date

    var body: some View {
        Text(at, style: .time)
            .font(WidgetFont.plex(9))
            .foregroundStyle(now.timeIntervalSince(at) >= WidgetSnapshot.staleAfter ? WidgetPalette.waiting : WidgetPalette.textFaint)
            .lineLimit(1).minimumScaleFactor(0.7)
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

/// One row per provider, each account a small cell: initials, percent used, its own reset
/// ("/1.3d"), a thin bar.
private struct Usage: View {
    let snapshot: WidgetSnapshot
    let now: Date
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: wide ? 7 : 5) {
            ForEach(snapshot.usageByProvider, id: \.provider) { row in
                HStack(alignment: .top, spacing: wide ? 6 : 5) {
                    Text(wide ? row.accounts[0].providerTitle : row.accounts[0].providerTag)
                        .font(WidgetFont.geist(wide ? 11 : 9)).foregroundStyle(WidgetPalette.textFaint)
                        .lineLimit(1)
                        .frame(width: wide ? 40 : 20, alignment: .leading)
                    // Three equal columns share whatever width the widget has, so rows line up on
                    // every phone. ponytail: a fourth account of one provider is cut.
                    ForEach(0..<3, id: \.self) { i in
                        if i < row.accounts.count {
                            Cell(usage: row.accounts[i], now: now, wide: wide)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Medium: "qi 44% /1.3d" on one line, shrunk to fit a narrow phone's column. Small has no room
/// for that, so the reset goes under it.
private struct Cell: View {
    let usage: WidgetSnapshot.Usage
    let now: Date
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if wide {
                // One Text, so a narrow phone's column shrinks the whole line instead of cutting the reset.
                (Text(name + " ").font(WidgetFont.geist(11)).foregroundColor(WidgetPalette.textDim)
                    + Text(percent).font(WidgetFont.plexMedium(12)).foregroundColor(tint)
                    + Text(reset.map { " " + $0 } ?? "").font(WidgetFont.plex(10)).foregroundColor(WidgetPalette.textFaint))
                    .lineLimit(1).minimumScaleFactor(0.6)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(name).font(WidgetFont.geist(9)).foregroundStyle(WidgetPalette.textDim)
                    Text(percent).font(WidgetFont.plexMedium(10)).foregroundStyle(tint)
                }
                .lineLimit(1).minimumScaleFactor(0.7)
            }
            if !wide, let reset { resetText(reset) }
            Capsule().fill(WidgetPalette.textFaint.opacity(0.3)).frame(height: 2)
                .overlay(alignment: .leading) {
                    Capsule().fill(tint).scaleEffect(x: min(max(usage.usedPercent, 0), 100) / 100, anchor: .leading)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reset: String? { usage.resetTag(now: now) }
    /// Labels are initials ("qi", "sd"); a long one (an email as the fallback id) must not push
    /// the percent and reset out of a narrow column.
    private var name: String { String(usage.shortName.prefix(4)) }
    private var percent: String { "\(Int(usage.usedPercent.rounded()))%" }

    private func resetText(_ text: String) -> some View {
        Text(text).font(WidgetFont.plex(8)).foregroundStyle(WidgetPalette.textFaint).lineLimit(1)
    }

    private var tint: Color {
        usage.usedPercent >= 85 ? WidgetPalette.limit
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
