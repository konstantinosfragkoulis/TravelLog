//
//  YearWrapped.swift
//  TravelLog
//

import Foundation

/// Shared renderer lookup with an explicit bundle seam for host-catalog
/// goldens. Nil preserves the production `String(localized:)` lookup path.
nonisolated func localizedRendererString(
    localized key: StaticString,
    defaultValue: String.LocalizationValue,
    bundle: LocalizedStringResource.BundleDescription?,
    locale: Locale
) -> String {
    // `LocalizedStringResource.locale` controls interpolation formatting but
    // `.main` still follows the process's preferred localization. An explicit
    // bundle URL makes Foundation select the catalog matching `locale`, which
    // is required for persisted English snapshots and locale-driven rerenders
    // after a per-app language change.
    let catalogBundle = bundle ?? .atURL(Bundle.main.bundleURL)
    return String(localized: LocalizedStringResource(
        key,
        defaultValue: defaultValue,
        locale: locale,
        bundle: catalogBundle
    ))
}

nonisolated struct NarrativeInputs: Codable, Sendable, Equatable {
    let year: Int
    let tripDisplayNames: [String]
    let tripStartDates: [Date]
    let longestTripName: String?
    let longestTripDays: Int?
    let farthestPlaceName: String?
    let farthestDistanceKm: Double?
    let firstTimeCountryISOCodes: [String]
}

nonisolated enum MysteryFact: Codable, Sendable, Equatable {
    case returnedCity(name: String, times: Int)
    case airportDays(count: Int)
    case shortestTrip(name: String, days: Int)

    func render(
        locale: Locale,
        bundle: LocalizedStringResource.BundleDescription? = nil
    ) -> String {
        switch self {
        case let .returnedCity(name, times):
            // `times` counts the year's trips there, the first visit among
            // them, so the sentence says visits rather than returns.
            return localizedRendererString(
                localized: "wrapped.mystery.visited-city-trips",
                defaultValue: "You visited \(name) on \(times, format: .number.grouping(.never)) trips this year.",
                bundle: bundle,
                locale: locale
            )
        case let .airportDays(count):
            if count == 1 {
                return localizedRendererString(
                    localized: "wrapped.mystery.airport-days.one",
                    defaultValue: "You spent \(count, format: .number.grouping(.never)) day in airports this year.",
                    bundle: bundle,
                    locale: locale
                )
            }
            return localizedRendererString(
                localized: "wrapped.mystery.airport-days.other",
                defaultValue: "You spent \(count, format: .number.grouping(.never)) days in airports this year.",
                bundle: bundle,
                locale: locale
            )
        case let .shortestTrip(name, days):
            if days == 1 {
                return localizedRendererString(
                    localized: "wrapped.mystery.shortest-trip.one",
                    defaultValue: "Your shortest trip was \(days, format: .number.grouping(.never)) day to \(name).",
                    bundle: bundle,
                    locale: locale
                )
            }
            return localizedRendererString(
                localized: "wrapped.mystery.shortest-trip.other",
                defaultValue: "Your shortest trip was \(days, format: .number.grouping(.never)) days to \(name).",
                bundle: bundle,
                locale: locale
            )
        }
    }
}

/// A persisted annual recap snapshot. Once generated, a `YearWrapped` is a
/// **historical artifact** — your 2026 Wrapped in 2030 should look exactly
/// the same as it did in 2026, even if you retroactively edit 2026 trips.
///
/// ## CloudKit considerations
///
/// - **One row per `year`**: the store's UNIQUE(year) with a natural-key id,
///   fetch-before-insert in `YearWrappedGenerator`, and sync merging another
///   device's copy into that row (`SyncMerge.yearWrapped`).
///
/// - All fields are either optional or have defaults → lightweight migration
///   from V10 is safe.
///
/// ## Stats storage
///
/// Pre-computed card data lives in `statsData` as an encoded `WrappedStats`
/// Codable struct. This keeps the schema compact (one blob instead of ~25
/// scalar columns) and lets the stats shape evolve without schema bumps.
/// Since we only ever fetch YearWrapped by year (never query by individual
/// stat values), the blob is the right trade-off.
///
/// Added in V11.
final class YearWrapped: PersistentModel {

    @Field var id: UUID = UUID()

    /// The calendar year this Wrapped covers (e.g., 2026).
    /// No `@Attribute(.unique)` — see class doc.
    @Field var year: Int = 0

    /// When this snapshot was generated. The deduplicator keeps the row with
    /// the largest immutable `id.uuidString` per year (same survivor on every
    /// device) and uses `(generatedAt, id.uuidString)` only to decide whether
    /// a deleted duplicate's content is newer and gets absorbed onto it,
    /// preserving the earliest `viewedAt`.
    @Field var generatedAt: Date = Date.now

    /// Set when the user first opens this Wrapped on any device.
    /// Syncs via CloudKit → other devices suppress the "ready" banner.
    @Field var viewedAt: Date? = nil

    /// Encoded `WrappedStats` containing all pre-computed card data.
    @Field var statsData: Data? = nil

    /// Year-level narrative paragraph (Card 10), rendered deterministically
    /// from the stats. Rows written before 2026-09-04 may hold a paragraph
    /// the on-device model wrote; the display resolver ignores it whenever
    /// `WrappedStats.narrativeInputs` is present.
    @Field var yearNarrative: String? = nil

    /// How the narrative was produced. Always "deterministic" for new rows;
    /// "foundationModels" survives only on rows from before 2026-09-04.
    @Field var yearNarrativeSourceRaw: String? = nil

    /// Fraction of the year's stays that have weather data (0.0–1.0).
    /// Card 5's LEGACY gate (≥ 0.7) — used only when the stats blob predates
    /// `WrappedStats.weatherExtremesSafe`.
    @Field var weatherCoverage: Double = 0

    /// Fraction of the year's stays with transit != .unknown (0.0–1.0).
    @Field var transitCoverage: Double = 0

    init(year: Int) {
        // One recap per year on every device: the id is the year's natural key.
        self.id = NaturalKey.id(entity: "YearWrapped", key: String(year))
        self.year = year
        self.generatedAt = .now
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<YearWrapped>(
        entity: "YearWrapped", table: "year_wrapped",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("year", \.year, get: { $0._year.stored }, set: { $0._year.stored = $1 }),
            .field("generated_at", \.generatedAt, get: { $0._generatedAt.stored }, set: { $0._generatedAt.stored = $1 }),
            .field("viewed_at", \.viewedAt, get: { $0._viewedAt.stored }, set: { $0._viewedAt.stored = $1 }),
            .field("stats_data", \.statsData, get: { $0._statsData.stored }, set: { $0._statsData.stored = $1 }),
            .field("year_narrative", \.yearNarrative, get: { $0._yearNarrative.stored }, set: { $0._yearNarrative.stored = $1 }),
            .field("year_narrative_source_raw", \.yearNarrativeSourceRaw, get: { $0._yearNarrativeSourceRaw.stored }, set: { $0._yearNarrativeSourceRaw.stored = $1 }),
            .field("weather_coverage", \.weatherCoverage, get: { $0._weatherCoverage.stored }, set: { $0._weatherCoverage.stored = $1 }),
            .field("transit_coverage", \.transitCoverage, get: { $0._transitCoverage.stored }, set: { $0._transitCoverage.stored = $1 }),
        ])
}

extension YearWrapped {
    /// The rows presentation shows, newest year first (one row per year:
    /// the store keeps `year` unique).
    static func presented(_ rows: [YearWrapped]) -> [YearWrapped] {
        rows.sorted { $0.year > $1.year }
    }

    /// `presented`'s row for one year.
    static func presented(year: Int, in rows: [YearWrapped]) -> YearWrapped? {
        rows.first { $0.year == year }
    }

    /// A year is new until its row was viewed.
    static func isNew(year: Int, in rows: [YearWrapped]) -> Bool {
        !rows.contains { $0.year == year && $0.viewedAt != nil }
    }
}

// MARK: - WrappedStats (Codable blob)

/// Pre-computed card data for all 10 Wrapped cards. Encoded to `Data`
/// and stored in `YearWrapped.statsData`.
///
/// **Forward-compatibility rule: every field added after first ship MUST be
/// `Optional`.** Synthesized `Codable` does NOT fall back to a property's
/// default value for a missing key — only `Optional` properties tolerate
/// absence. A new non-optional field (even a defaulted one like
/// `var x: Int = 0`) makes `decoded(from:)` fail on every blob written
/// before the field existed, silently wiping the user's Wrapped stats on
/// upgrade. `WrappedStatsForwardCompatTests` pins this rule against a
/// frozen pre-upgrade blob.
nonisolated struct WrappedStats: Codable, Sendable {

    // Card 1: Cold open
    var countriesVisited: Int = 0
    var citiesVisited: Int = 0
    var totalDaysAbroad: Int = 0

    // Card 2: Globe (hex indices stored separately — too large for this blob)
    var totalHexesVisited: Int = 0

    // Card 3: Longest trip
    var longestTripName: String?
    var longestTripDays: Int = 0

    /// Start of the longest trip. Nil on blobs written before this field
    /// existed (forward-compat rule), which simply omit the date line.
    var longestTripStartDate: Date?

    // Card 4: Farthest point
    var farthestDistanceKm: Double = 0
    var farthestPlaceName: String?

    // Card 5: Weather superlatives
    var hottestTempC: Double?
    var hottestLocality: String?
    var coldestTempC: Double?
    var coldestLocality: String?
    var rainiestTripName: String?
    var rainiestPrecipitationMm: Double?

    // Card 6: Transit breakdown
    var flightKm: Double = 0
    var driveKm: Double = 0
    var walkKm: Double = 0
    var totalGreatCircleKm: Double = 0

    // Card 7: New countries
    var newCountryCodes: [String] = []
    var mostVisitedCountryCode: String?
    var mostVisitedCountryTripCount: Int = 0

    // Card 8: Time balance
    var daysAbroad: Int = 0
    var daysAtHome: Int = 0

    /// New snapshots count all trip-span dates, including domestic travel.
    /// Absent on historical blobs, which retain their original narrative wording.
    var usesTripSpanDays: Bool?

    /// Days of the year lived at a temporary home outside any trip. They are
    /// part of `daysAbroad` on the snapshots that carry this field. Nil when
    /// no temporary home existed at generation, and on historical blobs.
    var daysStaying: Int?

    // Card 9: Mystery fact
    var mysteryFactText: String?
    var mysteryFact: MysteryFact?

    // Card 10: the structured inputs the deterministic narrative is rendered
    // from, in the viewer's language, at display time. `yearNarrative` on
    // the parent entity holds the English rendering for rows without inputs.
    var narrativeInputs: NarrativeInputs?

    /// Trips begun in each month of the recap year (12 bins, UTC frame),
    /// counted over every trip the recap admitted. The months card reads
    /// this, not `narrativeInputs.tripStartDates`, which holds only the
    /// narrative's capped sample. Nil on blobs written before this field
    /// existed (forward-compat rule).
    var tripStartMonthCounts: [Int]?

    // Metadata
    var tripsCompleted: Int = 0

    /// Whether the measured hottest/coldest were SAFE to display at
    /// generation time: no still-enrichable stay's seasonal ceiling/floor
    /// could plausibly beat them (`WeatherEnrichmentPlanner.extremesAreSafe`,
    /// evaluated at generation time). Replaces the blunt
    /// `weatherCoverage >= 0.7` gate for Card 5 on new artifacts; `nil` on
    /// pre-feature blobs, which keep the coverage gate (forward-compat rule:
    /// post-ship fields must be Optional).
    var weatherExtremesSafe: Bool?
}

extension WrappedStats {
    nonisolated func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    /// Trips begun in each calendar month of `year`, bucketed in the
    /// generator's UTC frame. Starts outside `year` are skipped.
    nonisolated static func monthCounts(of startDates: [Date], year: Int) -> [Int] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        var months = Array(repeating: 0, count: 12)
        for date in startDates where utc.component(.year, from: date) == year {
            months[utc.component(.month, from: date) - 1] += 1
        }
        return months
    }

    /// A blob synced from a newer build can carry an optional card this build cannot read
    /// (a new `MysteryFact` case, say), which fails the whole typed decode. Drop only the
    /// unreadable optional cards and retry, so the readable totals still display and the
    /// calendar privacy scrub can still inspect every name it knows. Nil means no retry helps.
    nonisolated static func decoded(from data: Data) -> WrappedStats? {
        let decoder = JSONDecoder()
        if let stats = try? decoder.decode(WrappedStats.self, from: data) { return stats }
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        func dropUnreadable<Card: Decodable>(_ key: String, as type: Card.Type) {
            guard let value = object[key], !(value is NSNull) else { return }
            if let card = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
               (try? decoder.decode(type, from: card)) != nil { return }
            object.removeValue(forKey: key)
        }
        dropUnreadable("mysteryFact", as: MysteryFact.self)
        dropUnreadable("narrativeInputs", as: NarrativeInputs.self)
        guard let repaired = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? decoder.decode(WrappedStats.self, from: repaired)
    }
}

nonisolated extension WrappedStats {
    /// The year as shown: first visits to countries the user had been to
    /// before Travel Log (`RememberedCountriesStorage`) are none, so they
    /// leave the First Visits card and the narrative's first-time sentence.
    /// Applied when shown, so marking a country later corrects every year.
    func excludingFirstVisits(to earlier: Set<String>) -> WrappedStats {
        guard !earlier.isEmpty else { return self }
        var shown = self
        shown.newCountryCodes = newCountryCodes.filter { !earlier.contains($0) }
        if let inputs = narrativeInputs {
            shown.narrativeInputs = NarrativeInputs(
                year: inputs.year,
                tripDisplayNames: inputs.tripDisplayNames,
                tripStartDates: inputs.tripStartDates,
                longestTripName: inputs.longestTripName,
                longestTripDays: inputs.longestTripDays,
                farthestPlaceName: inputs.farthestPlaceName,
                farthestDistanceKm: inputs.farthestDistanceKm,
                firstTimeCountryISOCodes: inputs.firstTimeCountryISOCodes.filter { !earlier.contains($0) })
        }
        return shown
    }
}
