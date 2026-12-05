import SwiftUI
import WidgetKit

struct TravelStatsEntry: TimelineEntry {
    let date: Date
    let countryCount: Int
    let cityCount: Int
    let tripCount: Int
    let hexCount: Int
    /// A required read failed: the placeholder renders redacted rather than
    /// as counts that look real.
    var isRedacted = false

    static var unavailable: TravelStatsEntry {
        TravelStatsEntry(date: .now, countryCount: 12, cityCount: 45, tripCount: 8, hexCount: 234,
                         isRedacted: true)
    }
}

struct TravelStatsProvider: TimelineProvider {

    func placeholder(in context: Context) -> TravelStatsEntry {
        TravelStatsEntry(date: .now, countryCount: 12, cityCount: 45, tripCount: 8, hexCount: 234)
    }

    func getSnapshot(in context: Context, completion: @escaping (TravelStatsEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        completion(fetchEntry().entry)
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TravelStatsEntry>) -> Void) {
        let fetched = fetchEntry()
        guard !fetched.retrySoon else {
            completion(Timeline(entries: [fetched.entry], policy: .after(WidgetSupport.retryDate)))
            return
        }
        let entry = fetched.entry
        let nextUpdate = Calendar.current.date(byAdding: .hour, value: 6, to: entry.date) ?? entry.date.addingTimeInterval(6 * 3600)
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }

    /// One snapshot read per attempt, shared by snapshots and timelines.
    /// No snapshot, or a stats section the app could not read: the redacted
    /// placeholder and a short retry. Neither is an empty history.
    private func fetchEntry() -> (entry: TravelStatsEntry, retrySoon: Bool) {
        guard let stats = WidgetSupport.snapshot(for: "TravelStatsWidget")?.travelStats else {
            return (.unavailable, true)
        }

        // `passportData.countries` is tracked-only; the caller owes the
        // remembered union (see `RememberedCountriesMirror`).
        let remembered = RememberedCountriesMirror.codes(
            appGroupIdentifier: WidgetSupport.appGroupIdentifier
        )

        return (TravelStatsEntry(
            date: .now,
            countryCount: Set(stats.countryCodes).union(remembered).count,
            cityCount: stats.cityCount,
            tripCount: stats.tripCount,
            hexCount: stats.hexCount
        ), false)
    }
}

struct TravelStatsWidgetView: View {

    let entry: TravelStatsEntry


    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                statCell(icon: "flag.fill", value: entry.countryCount, label: WidgetSupport.localizedString("widget.travel-stats.countries", defaultValue: "Countries"))
                statCell(icon: "building.2.fill", value: entry.cityCount, label: WidgetSupport.localizedString("widget.travel-stats.cities", defaultValue: "Cities"))
            }
            Spacer(minLength: 6)
            HStack(alignment: .top, spacing: 12) {
                statCell(icon: "airplane", value: entry.tripCount, label: WidgetSupport.localizedString("widget.travel-stats.trips", defaultValue: "Trips"))
                statCell(icon: "hexagon.fill", value: entry.hexCount, label: WidgetSupport.localizedString("widget.travel-stats.hexes", defaultValue: "Hexes"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .redacted(reason: entry.isRedacted ? .placeholder : [])
    }

    /// The Stats year block's figure: rounded number over its label, the
    /// label led by a cobalt glyph.
    @ViewBuilder
    private func statCell(icon: String, value: Int, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: WidgetSupport.formatInteger(value))
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tint)
                    .widgetAccentable()
                    .accessibilityHidden(true)
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // One element per stat: "12 Countries".
        .accessibilityElement(children: .combine)
    }
}

struct TravelStatsWidget: Widget {
    let kind = "TravelStatsWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: TravelStatsProvider()) { entry in
            TravelStatsWidgetView(entry: entry)
                .widgetURL(URL(string: "travellog://stats"))
                .containerBackground(WidgetTheme.card, for: .widget)
                .environment(\.locale, WidgetSupport.appLocale)
        }
        .configurationDisplayName("Travel Stats")
        .description("Countries, cities, trips, and hexes at a glance.")
        .supportedFamilies([.systemSmall])
    }
}
