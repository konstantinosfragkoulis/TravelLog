//
//  UpcomingTripWidget.swift
//  TravelLogWidgets
//
//  Countdown to the next calendar-detected journey. The app chains the
//  `PlannedTrip` rows with the SAME `PlannedTripChainer` read the app's
//  Trips-list card and the Next Trip intent use
//  (`PlannedTripChainer.storeInputs`), for every instant from its read on,
//  and writes the result into the snapshot (`SharedWidgetSnapshot.Upcoming`),
//  so the widget, Siri, and the app always name the same next journey.
//

import SwiftUI
import WidgetKit

struct UpcomingTripEntry: TimelineEntry {
    let date: Date
    let journeyName: String
    let dateRange: String
    let daysUntilStart: Int
    let isOngoing: Bool
    let isEmpty: Bool
    /// A required read failed: the sample renders redacted rather than as
    /// "No upcoming trips" or a journey the app would not name.
    var isRedacted = false

    static var unavailable: UpcomingTripEntry {
        var entry = sample
        entry.isRedacted = true
        return entry
    }

    static func empty(at date: Date) -> UpcomingTripEntry {
        UpcomingTripEntry(date: date, journeyName: "", dateRange: "", daysUntilStart: 0, isOngoing: false, isEmpty: true)
    }

    static var sample: UpcomingTripEntry {
        let locale = WidgetSupport.appLocale
        let calendar = Calendar.current
        let start = calendar.date(from: DateComponents(year: 2027, month: 5, day: 23))!
        let end = calendar.date(from: DateComponents(year: 2027, month: 5, day: 31))!
        let range = DateRangeText.format(
            start..<end, Date.IntervalFormatStyle(locale: locale).day().month(.abbreviated)
        )
        return UpcomingTripEntry(date: .now, journeyName: "Cephalonia → Ios", dateRange: range, daysUntilStart: 12, isOngoing: false, isEmpty: false)
    }
}

struct UpcomingTripProvider: TimelineProvider {

    func placeholder(in context: Context) -> UpcomingTripEntry {
        .sample
    }

    func getSnapshot(in context: Context, completion: @escaping (UpcomingTripEntry) -> Void) {
        if context.isPreview {
            completion(.sample)
            return
        }
        guard let upcoming = readUpcoming() else {
            completion(.unavailable)
            return
        }
        completion(Self.entry(upcoming.journey(at: .now), at: .now, locale: WidgetSupport.appLocale))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UpcomingTripEntry>) -> Void) {
        // Unavailable (no snapshot, or a section the app could not read):
        // only that entry, on the short retry.
        guard let upcoming = readUpcoming() else {
            completion(Timeline(entries: [.unavailable], policy: .after(WidgetSupport.retryDate)))
            return
        }
        let now = Date.now
        let locale = WidgetSupport.appLocale
        // Refresh at the next local midnight: the countdown only changes at
        // the day boundary, and the app rewrites the snapshot and reloads
        // when detections change. Before it, an entry wherever the journey
        // named changes (a leg that stops counting, a temporary home that
        // ends, a journey that starts and is already under way) and at the
        // departure of a journey named, so a timed first leg flips to
        // "On trip" without waiting for midnight.
        let refresh = WidgetSupport.nextDayBoundaryRefresh(after: now)
        var dates = Set<Date>()
        var named = [upcoming.journey(at: now)]
        for change in upcoming.changes where change.date > now && change.date < refresh {
            dates.insert(change.date)
            named.append(change.journey)
        }
        for journey in named {
            if let start = journey?.startDate, start > now, start < refresh { dates.insert(start) }
        }
        let entries = [Self.entry(upcoming.journey(at: now), at: now, locale: locale)]
            + dates.sorted().map { Self.entry(upcoming.journey(at: $0), at: $0, locale: locale) }
        completion(Timeline(entries: entries, policy: .after(refresh)))
    }

    /// One snapshot read per attempt. No snapshot, or an upcoming section
    /// the app could not read (a failed planned-trip, Home or ongoing-trip
    /// read changes which journey is named): nil, the unavailable entry.
    private func readUpcoming() -> SharedWidgetSnapshot.Upcoming? {
        WidgetSupport.snapshot(for: "UpcomingTripWidget")?.upcoming
    }

    /// The entry for `journey` as of `date`.
    private static func entry(
        _ journey: SharedWidgetSnapshot.Upcoming.Journey?, at date: Date, locale: Locale
    ) -> UpcomingTripEntry {
        guard let journey else { return .empty(at: date) }
        let calendar = Calendar.current
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: journey.startDate)
        ).day ?? 0
        let range = DateRangeText.format(
            journey.startDate..<max(journey.startDate, journey.displayEndDate),
            Date.IntervalFormatStyle(locale: locale).day().month(.abbreviated)
        )
        return UpcomingTripEntry(
            date: date,
            journeyName: journey.name,
            dateRange: range,
            daysUntilStart: max(0, days),
            isOngoing: journey.startDate <= date,
            isEmpty: false
        )
    }
}

struct UpcomingTripWidgetView: View {
    var entry: UpcomingTripEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if entry.isEmpty {
            VStack(spacing: 4) {
                Image(systemName: "calendar.badge.clock")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .widgetAccentable()
                Text(WidgetSupport.localizedString(
                    "No upcoming trips", defaultValue: "No upcoming trips"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if entry.isOngoing && family != .accessoryRectangular {
                    // Saffron marks only what is happening now.
                    WidgetActivePill(text: ongoingText)
                } else {
                    Label(entry.isOngoing ? ongoingText : countdownText, systemImage: "calendar.badge.clock")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                }
                Spacer(minLength: 0)
                Text(entry.journeyName)
                    .font(family == .accessoryRectangular ? .headline : .title3.bold())
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                Text(entry.dateRange)
                    .font(family == .accessoryRectangular ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .redacted(reason: entry.isRedacted ? .placeholder : [])
        }
    }

    private var ongoingText: String {
        WidgetSupport.localizedString(
            "widget.upcoming-trip.status.ongoing", defaultValue: "On trip")
    }

    private var countdownText: String {
        entry.daysUntilStart == 1
            ? WidgetSupport.localizedFormat(
                "widget.upcoming-trip.countdown.one",
                defaultValue: "In %@ day",
                arguments: [WidgetSupport.formatInteger(entry.daysUntilStart)])
            : WidgetSupport.localizedFormat(
                "widget.upcoming-trip.countdown.other",
                defaultValue: "In %@ days",
                arguments: [WidgetSupport.formatInteger(entry.daysUntilStart)])
    }
}

struct UpcomingTripWidget: Widget {
    let kind: String = "UpcomingTripWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: UpcomingTripProvider()) { entry in
            UpcomingTripWidgetView(entry: entry)
                .containerBackground(WidgetTheme.card, for: .widget)
                .environment(\.locale, WidgetSupport.appLocale)
        }
        .configurationDisplayName("Upcoming Trip")
        .description("Countdown to the next trip detected from your calendar.")
        .supportedFamilies([.systemSmall, .accessoryRectangular])
    }
}
