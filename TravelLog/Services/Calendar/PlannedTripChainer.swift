//
//  PlannedTripChainer.swift
//  TravelLog
//

import Foundation

/// One display card's worth of chained planned-trip legs: "home port →
/// Cephalonia → Lefkada → home port" across several calendar events is ONE
/// journey named "Cephalonia → Lefkada". Value type built at render time; nothing
/// here persists; the underlying `PlannedTrip` rows keep their own per-leg
/// lifecycle (matching/expiry stays per-row).
///
/// The name says only where the geocoder agrees with the event. A leg names a
/// place its own text states and the scan's forward-geocode confirmed, else
/// the confirmed country, else nothing; a journey with no named leg reads as
/// a generic upcoming trip. Event text never becomes the name by itself.
nonisolated struct PlannedJourney: Identifiable, Sendable, Equatable {

    /// One confirmed name: a place as the event or the geocoder spells it,
    /// or a country by ISO code, localized when displayed.
    enum TitlePlace: Sendable, Equatable, Hashable {
        case place(String)
        case country(String)
    }

    /// The earliest leg's row id — stable across re-renders of the same chain.
    let id: UUID
    /// Every member `PlannedTrip` row id, chronological. Dismissing the
    /// journey dismisses all of them.
    let legIDs: [UUID]
    /// Destination names the titles' routes give, in visit order, transit and
    /// return legs excluded. Structural (chaining, search); the name reads
    /// `titlePlaces`.
    let destinations: [String]
    /// What the name says, in visit order: confirmed places, then countries
    /// no named place already lies in.
    var titlePlaces: [TitlePlace] = []
    /// Earliest leg's title, shown beside a generic name and searched.
    let fallbackTitle: String
    let startDate: Date
    let endDate: Date
    /// Highest confidence among the legs (one strong leg vouches for the
    /// chain it anchors).
    let confidence: PlannedTripConfidence

    /// The name in the app's language, which `Locale.current` does not
    /// carry: Portuguese with a US region reads as an unsupported `pt-US`.
    var displayName: String {
        displayName(languageTag: AppLanguagePreference.currentTag())
    }

    /// Whether any leg confirmed a place or country to name the journey by.
    var isNamed: Bool { !titlePlaces.isEmpty }

    /// Locale-explicit route rendering for widgets.
    func displayName(locale: Locale) -> String {
        displayName(languageTag: Self.languageTag(for: locale))
    }

    /// The supported app language `locale` asks for. A language whose
    /// region picks no shipped variant (`pt_US`, `zh_US`) takes the app's or
    /// the user's variant of it, else its first shipped one, not English.
    static func languageTag(for locale: Locale) -> String {
        if let tag = AppLanguagePreference.normalizedSupportedTag(
            FMLanguagePolicy.canonicalLanguageTag(for: locale)) {
            return tag
        }
        guard let language = locale.language.languageCode?.identifier.lowercased() else { return "en" }
        let candidates = [AppLanguagePreference.currentTag()] + AppLanguagePreference.preferredTags()
            + AppLanguagePreference.supportedTags.sorted()
        return candidates.first { $0.split(separator: "-").first.map(String.init) == language } ?? "en"
    }

    /// Language-explicit rendering. The journey itself is structured data;
    /// the route separator, country names and the generic name are
    /// localized, and nothing is generated or persisted by this display path.
    func displayName(languageTag rawLanguageTag: String) -> String {
        let languageTag = AppLanguagePreference.normalizedSupportedTag(rawLanguageTag) ?? "en"
        guard isNamed else {
            return AppLanguagePreference.localizedString(
                key: "planned-trip.display-name.generic",
                defaultValue: "Upcoming Trip",
                languageTag: languageTag)
        }
        let separator = AppLanguagePreference.localizedString(
            key: "planned-trip.display-name.route-separator",
            defaultValue: " → ",
            languageTag: languageTag)
        let countryLocale = Locale(identifier: languageTag)
        return titlePlaces.map { place in
            switch place {
            case .place(let name): name
            case .country(let code): countryLocale.localizedString(forRegionCode: code) ?? code
            }
        }
        .joined(separator: separator)
    }

    /// All-day legs end at the next midnight; display the last covered day.
    func displayDateRange(calendar: Calendar = .current) -> Range<Date> {
        var end = max(startDate, endDate)
        if end > startDate, calendar.startOfDay(for: end) == end {
            end = end.addingTimeInterval(-1)
        }
        return startDate..<end
    }

    var legCount: Int { legIDs.count }
}

/// Deterministic, display-time grouping of planned-trip rows into journeys —
/// the future-lane analogue of `TripClassifier` assembling stays into one
/// `Trip`. Pure functions over value inputs (same testing shape as
/// `PlannedTripDetector`); no AI, no geocoding. An island-hopping itinerary
/// (3 "Trip to X" + 3 "Boat: … from A to B" events) must render as one
/// journey with the return leg recognized, not as a stack of six sibling
/// cards.
nonisolated enum PlannedTripChainer {

    /// Value slice of a `PlannedTrip` row (`@Model`s never enter pure logic).
    struct Leg: Sendable, Equatable {
        let id: UUID
        let title: String
        let startDate: Date
        let endDate: Date
        let confidence: PlannedTripConfidence
        /// The event's location text, and what the scan's forward-geocode
        /// resolved for the leg (nil until it resolves).
        let locationText: String?
        let resolvedLocality: String?
        let resolvedISOCountryCode: String?
        /// The anchor's coordinate (`PlannedLegResolver`), nil until placed.
        let resolvedLatitude: Double?
        /// The row's signal tags, placement tags included.
        let signals: [String]

        init(id: UUID, title: String, startDate: Date, endDate: Date, confidence: PlannedTripConfidence,
             locationText: String? = nil, resolvedLocality: String? = nil,
             resolvedISOCountryCode: String? = nil, resolvedLatitude: Double? = nil,
             signals: [String] = []) {
            self.id = id
            self.title = title
            self.startDate = startDate
            self.endDate = endDate
            self.confidence = confidence
            self.locationText = locationText
            self.resolvedLocality = resolvedLocality
            self.resolvedISOCountryCode = resolvedISOCountryCode
            self.resolvedLatitude = resolvedLatitude
            self.signals = signals
        }

        /// The leg's row, as chaining reads it.
        init(_ row: PlannedTrip) {
            self.init(id: row.id, title: row.title, startDate: row.startDate, endDate: row.endDate,
                      confidence: row.confidence, locationText: row.locationText,
                      resolvedLocality: row.resolvedLocality,
                      resolvedISOCountryCode: row.resolvedISOCountryCode,
                      resolvedLatitude: row.resolvedLatitude,
                      signals: row.signals)
        }
    }

    /// The place names that mark home for a leg: a Home's at every date, a
    /// temporary home's only for a leg that overlaps its dates. A leg wholly
    /// before a temporary home starts, or wholly after it ends, is ordinary
    /// travel there: "Trip to Brussels" a month before a Brussels semester
    /// starts is a destination, not a return. A leg that touches the dates
    /// (one crossing either end included) treats the base as home.
    nonisolated struct HomeNames: Sendable, Equatable, ExpressibleByArrayLiteral {
        /// A temporary home's names and the dates they mark home: the stored
        /// `[startedAt, endedAt]`, nil end for open-ended.
        nonisolated struct Dated: Sendable, Equatable {
            let names: [String]
            let startedAt: Date
            let endedAt: Date?

            /// Whether `[start, end]` shares any instant with these dates.
            /// An all-day leg ending at the start's midnight lies wholly before it.
            func overlaps(start: Date, end: Date) -> Bool {
                if let endedAt, start > endedAt { return false }
                return start >= startedAt || end > startedAt
            }
        }

        var permanent: [String]
        var temporary: [Dated]

        init(permanent: [String], temporary: [Dated] = []) {
            self.permanent = permanent
            self.temporary = temporary
        }

        init(arrayLiteral elements: String...) {
            self.init(permanent: elements)
        }

        /// Whether `name` marks home for some leg: a Home's, or a temporary
        /// home's at some date.
        func contains(_ name: String) -> Bool {
            permanent.contains(name) || temporary.contains { $0.names.contains(name) }
        }

        /// Normalized names that mark home for a leg over `[start, end]`.
        func normalized(start: Date, end: Date) -> Set<String> {
            var names = permanent
            for dated in temporary where dated.overlaps(start: start, end: end) {
                names += dated.names
            }
            return Set(names.map(PlannedTripChainer.normalized).filter { !$0.isEmpty })
        }

        /// The names the store's Homes and temporary homes give: a Home's
        /// label, locality and administrative area, and the same for each
        /// temporary home (twins collapsed) that has not ended by `now`,
        /// with its dates. An ended one adds nothing.
        static func from(homes: [Home], temporaryHomes: [TemporaryHome], now: Date) -> HomeNames {
            let permanent = homes
                .filter { !$0.isDeleted }
                .flatMap { [$0.label, $0.locality ?? "", $0.administrativeArea ?? ""] }
            let temporary = HomeAnchors.collapsingTwins(temporaryHomes.filter { !$0.isDeleted })
                .filter { ($0.endedAt ?? .distantFuture) >= now }
                .map {
                    Dated(names: [$0.label, $0.locality ?? "", $0.administrativeArea ?? ""],
                          startedAt: $0.startedAt, endedAt: $0.endedAt)
                }
            return HomeNames(permanent: permanent, temporary: temporary)
        }
    }

    /// Two legs belong to the same journey when the next starts within this
    /// gap of the running chain's end. Generous on purpose — an island hop
    /// with an unbooked middle day is still one journey; two separate
    /// weekend trips a week apart are not. Tunable, like every threshold
    /// in this app.
    static let chainGapSeconds: TimeInterval = 48 * 60 * 60

    // MARK: - Chaining

    /// Whether a journey card should be suppressed because the travel it
    /// predicted is ALREADY HAPPENING as a real ongoing `Trip`:
    /// `CalendarEnricher.applyScan` retires an `.upcoming`
    /// `PlannedTrip` only after its `endDate` passes, so without this
    /// check a started journey would render under "Upcoming" next to the
    /// "Currently Traveling" row for the ENTIRE trip — reading as a second
    /// trip. A journey is superseded once it has started (`startDate` at
    /// or before now) and any ongoing trip's window overlaps it (an
    /// ongoing trip is `[start, ∞)`, so overlap ⇔ `start ≤ journeyEnd`).
    /// Future journeys always render; a started journey with NO ongoing
    /// trip still renders (detection may have missed the trip — the card
    /// is then the only trace).
    static func journeyIsSupersededByOngoingTrip(
        journeyStart: Date,
        journeyEnd: Date,
        now: Date,
        ongoingTripStartDates: [Date]
    ) -> Bool {
        guard journeyStart <= now else { return false }
        return ongoingTripStartDates.contains { $0 <= journeyEnd }
    }

    /// The single next journey the Upcoming Trip widget and the Next Trip
    /// intent name: medium+ confidence, minus journeys an ongoing trip
    /// already covers, earliest first. Mirrors the Trips-list card.
    static func nextJourney(
        from legs: [Leg],
        homeNames: HomeNames,
        now: Date,
        ongoingTripStartDates: [Date]
    ) -> PlannedJourney? {
        journeys(from: legs, homeNames: homeNames)
            .filter { $0.confidence != .low }
            .filter {
                !journeyIsSupersededByOngoingTrip(
                    journeyStart: $0.startDate,
                    journeyEnd: $0.endDate,
                    now: now,
                    ongoingTripStartDates: ongoingTripStartDates
                )
            }
            .min { $0.startDate < $1.startDate }
    }

    /// When the Upcoming Trip widget should flip to "On trip": the journey's
    /// start, if it falls after `now` and before the timeline's `refresh`.
    /// A timed first leg (a 14:00 flight) otherwise stays on the countdown
    /// until the next midnight reload.
    static func startTransitionDate(journeyStart: Date, now: Date, refresh: Date) -> Date? {
        journeyStart > now && journeyStart < refresh ? journeyStart : nil
    }

    /// Groups legs into journeys. A journey runs from the leg that takes the
    /// user away to the leg that brings them home, however many days apart:
    /// an outbound flight and its return a week later are one trip, whatever
    /// lies between them. Each leg's sides come from its stored placement
    /// (`PlannedLegResolver`): which end is home is measured, not named.
    /// A row the scan placed before this rule existed reads its sides from its
    /// title and `homeNames` instead (`movement(of:)`).
    ///
    /// # Boundaries
    ///
    /// - A leg that arrives home closes the journey (the island hop's
    ///   trailing "Trip to <home>" block is a stay at home and is skipped).
    /// - A leg that leaves home starts a new journey, unless it overlaps the
    ///   open one ("Trip to Rome" from 00:00, the 08:00 flight to Rome).
    /// - While an outbound leg waits for its return, legs up to
    ///   `openJourneyGapSeconds` later still belong; a journey of stays only
    ///   breaks at a `chainGapSeconds` gap, unless the next stay is at the same
    ///   place as a short stay event before it still waiting for its pair (a
    ///   hotel's check-in and check-out events).
    /// - A return leg with no journey before it starts none: the trip it ends
    ///   began outside the calendar, or is already under way.
    static func journeys(from legs: [Leg], homeNames: HomeNames) -> [PlannedJourney] {
        guard !legs.isEmpty else { return [] }
        guard legs.contains(where: { !Set($0.signals).isDisjoint(with: PlacementTag.all) }) else {
            return legacyJourneys(from: legs, homeNames: homeNames)
        }

        // Memoized by the leg's dates: legs on the same dates share them.
        var homeKeysByDates: [ClosedRange<Date>: Set<String>] = [:]
        func homeKeys(_ leg: Leg) -> Set<String> {
            let dates = leg.startDate...max(leg.startDate, leg.endDate)
            if let cached = homeKeysByDates[dates] { return cached }
            let keys = homeNames.normalized(start: leg.startDate, end: leg.endDate)
            homeKeysByDates[dates] = keys
            return keys
        }

        // Deterministic order: (startDate, endDate, uuid) is a strict total
        // order, so shuffled inputs produce identical journeys.
        let sorted = legs.sorted {
            if $0.startDate != $1.startDate { return $0.startDate < $1.startDate }
            if $0.endDate != $1.endDate { return $0.endDate < $1.endDate }
            return $0.id.uuidString < $1.id.uuidString
        }

        var chains: [[Moved]] = []
        var current: [Moved] = []
        var currentEnd = Date.distantPast
        var awaitingReturn = false

        func close() {
            if !current.isEmpty { chains.append(current) }
            current = []
            awaitingReturn = false
        }

        for leg in sorted {
            let move = movement(of: leg, homeKeys: homeKeys(leg))
            // Not travel: a stay at home, a hop between two home-side places,
            // a placeless low-confidence leg (a recurring "check-in" must not
            // be absorbed into a real trip).
            if !move.isTransport && move.to == .home { continue }
            if move.isTransport && move.to == .home && move.from == .home { continue }
            if leg.confidence == .low && move.name == nil && move.to != .away && !move.isTransport { continue }
            let moved = Moved(leg: leg, move: move)

            if !current.isEmpty {
                let overlaps = leg.startDate < currentEnd
                let gap = leg.startDate.timeIntervalSince(currentEnd)
                let leavesHome = move.isTransport && move.from == .home && move.to != .home
                // A check-in event waiting for its check-out: short stay
                // events at this place pair up (check-in, check-out), so one
                // is still open when the journey holds an odd number of them.
                // A pair already closed waits for nothing: the same hotel
                // booked again two weeks later is another trip, as are two
                // multi-day blocks at one place weeks apart.
                let samePlaceStay = !move.isTransport && move.nameKey.map { key in
                    current.filter {
                        !$0.move.isTransport && $0.move.nameKey == key
                            && $0.leg.endDate.timeIntervalSince($0.leg.startDate)
                                < multiDayEventSeconds
                    }.count % 2 == 1
                } ?? false
                let joins: Bool
                if leavesHome {
                    joins = overlaps
                } else {
                    joins = overlaps
                        || gap <= (awaitingReturn ? openJourneyGapSeconds : chainGapSeconds)
                        || (samePlaceStay && gap <= openJourneyGapSeconds)
                }
                if joins {
                    current.append(moved)
                    currentEnd = max(currentEnd, leg.endDate)
                    if move.isTransport {
                        if move.to == .home {
                            close()
                        } else {
                            // Only a leg to a known away place leaves the
                            // user away; one to somewhere unwritten may well
                            // be the way home ("Flight EK 800" a week after
                            // "Flight TK 127"): wait no longer.
                            awaitingReturn = move.to == .away || move.from == .home
                        }
                    }
                    continue
                }
                close()
            }
            // A return with nothing open before it starts nothing.
            if move.isTransport && move.to == .home { continue }
            // A booking's check-out keeps the hotel's hour (11:00), which
            // can fall after the flight home: a stay at a place of the trip
            // that just closed, the same day, belongs to that trip.
            if !move.isTransport, current.isEmpty, let key = move.nameKey, var last = chains.last,
               let lastEnd = last.map(\.leg.endDate).max(),
               leg.startDate.timeIntervalSince(lastEnd) < lateCheckOutSeconds,
               last.contains(where: { $0.move.nameKey == key }) {
                last.append(moved)
                chains[chains.count - 1] = last
                continue
            }
            current = [moved]
            currentEnd = leg.endDate
            awaitingReturn = move.isTransport
        }
        close()

        return chains.map { journey(from: $0, homeKeys: homeKeys) }
    }

    /// While an outbound leg waits for its return, a later leg this close
    /// to the journey's last one still belongs to it.
    static let openJourneyGapSeconds: TimeInterval = 30 * 24 * 60 * 60

    /// An event longer than this is a multi-day block, not a point event
    /// like a check-in (`PlannedTripDetector.multiDayThresholdSeconds`; the
    /// widget, which chains without the detector, keeps its own copy).
    static let multiDayEventSeconds: TimeInterval = 20 * 60 * 60

    /// The signal tags `PlannedLegResolver` stores on a placed row
    /// (`PlannedTrip.signalsRaw`). Defined here so the widget, which chains
    /// stored rows but never places them, reads the same names.
    enum PlacementTag {
        static let transport = "transport"
        static let toHome = "toHome"
        static let toAway = "toAway"
        static let fromHome = "fromHome"
        static let fromAway = "fromAway"
        static let stayHome = "stayHome"
        static let stayAway = "stayAway"
        /// Every tag; a row carrying any of them was placed.
        static let all: Set<String> = [transport, toHome, toAway, fromHome, fromAway, stayHome, stayAway]
    }

    /// How soon after a trip's last leg its hotel check-out may start.
    static let lateCheckOutSeconds: TimeInterval = 12 * 60 * 60

    /// A transport leg whose next departure follows within this long of its
    /// arrival lands at a connection, not a destination.
    static let connectionSeconds: TimeInterval = 10 * 60 * 60

    // MARK: - Movement

    /// Which side of home each end of a leg lies on.
    enum Side: Sendable, Equatable { case home, away, unknown }

    /// How one leg moves the user, and the place it names.
    struct Movement: Sendable, Equatable {
        let isTransport: Bool
        /// Where a transport leg arrives; where a stay is.
        let to: Side
        /// Where a transport leg leaves from (`.unknown` for a stay).
        let from: Side
        let name: PlannedJourney.TitlePlace?
        let iso: String?

        var nameKey: String? {
            switch name {
            case .place(let value)?: let key = PlannedTripChainer.normalized(value); return key.isEmpty ? nil : key
            case .country(let code)?: return "country:" + code
            case nil: return nil
            }
        }
    }

    private struct Moved {
        let leg: Leg
        let move: Movement
    }

    /// A leg's movement: its stored placement when the scan placed it, else
    /// what its title says against the names of home (rows written before
    /// placement or by a scan that could not place them yet, and tests that
    /// build legs from titles).
    static func movement(of leg: Leg, homeKeys: Set<String>) -> Movement {
        let tags = Set(leg.signals)
        let iso = leg.resolvedISOCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !tags.isDisjoint(with: PlacementTag.all) {
            let locality = leg.resolvedLocality?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasAnchor = leg.resolvedLatitude != nil || !locality.isEmpty
            let name: PlannedJourney.TitlePlace? = !hasAnchor ? nil
                : !locality.isEmpty ? .place(locality)
                : (iso?.isEmpty == false ? .country(iso!) : nil)
            if tags.contains(PlacementTag.transport) {
                let to: Side = tags.contains(PlacementTag.toHome) ? .home
                    : tags.contains(PlacementTag.toAway) ? .away : .unknown
                let from: Side = tags.contains(PlacementTag.fromHome) ? .home
                    : tags.contains(PlacementTag.fromAway) ? .away : .unknown
                return Movement(isTransport: true, to: to, from: from, name: name, iso: iso)
            }
            let to: Side = tags.contains(PlacementTag.stayHome) ? .home
                : tags.contains(PlacementTag.stayAway) ? .away : .unknown
            return Movement(isTransport: false, to: to, from: .unknown, name: name, iso: iso)
        }

        // Legacy reading, as `legacyJourneys` reads such a row: its sides
        // from the title's route against the names of home. A row with a
        // location stored that location's geocode, for a transport event
        // where it leaves from, not the away end a placed row stores: that
        // place and the location say nothing about where the leg goes
        // ("Flight to Paris" at a London airport is not a return). With no
        // location, the stored place is the title's own place. Any account
        // of home still names nothing.
        let route = extractRoute(title: leg.title)
        // "Flight to Paris" is a leg as much as "Flight: … from A to B".
        let firstWord = leg.title.lowercased().split(whereSeparator: { !$0.isLetter }).first.map(String.init)
        let isTransport = isTransitLeg(title: leg.title)
            || (route.destination != nil && firstWord.map(transportTitleWords.contains) == true)
        let storedPlaceIsTitles = (leg.locationText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        func isHome(_ texts: [String?]) -> Bool {
            texts.compactMap { $0.map(normalized) }.contains { !$0.isEmpty && homeKeys.contains($0) }
        }
        let goesHome = isHome([route.destination, storedPlaceIsTitles ? leg.resolvedLocality : nil])
        let hasStoredPlace = leg.resolvedLocality != nil || leg.resolvedISOCountryCode != nil
        let to: Side = goesHome ? .home
            : (route.destination != nil || (storedPlaceIsTitles && hasStoredPlace)) ? .away
            : .unknown
        let from: Side = route.origin.map { homeKeys.contains(normalized($0)) ? .home : .unknown } ?? .unknown
        let name = isHome([route.destination, leg.resolvedLocality, leg.locationText]) ? nil
            : titlePlace(for: leg, destination: route.destination)
        return Movement(isTransport: isTransport, to: to, from: from, name: name, iso: iso)
    }

    /// `toDestinationRegex`'s first words that name a vehicle, not a stay.
    private static let transportTitleWords: Set<String> = [
        "flight", "drive", "ferry", "boat", "train", "bus", "sail", "sailing",
    ]

    private static func journey(from chain: [Moved], homeKeys: (Leg) -> Set<String>) -> PlannedJourney {
        let legs = chain.map(\.leg)
        let rank: [PlannedTripConfidence: Int] = [.low: 0, .medium: 1, .high: 2]
        let confidence = legs.map(\.confidence).max { (rank[$0] ?? 0) < (rank[$1] ?? 0) } ?? .low
        let places = titlePlaces(chain: chain, homeKeys: homeKeys)
        return PlannedJourney(
            id: legs[0].id,
            legIDs: legs.map(\.id),
            destinations: places.compactMap {
                if case .place(let name) = $0 { return name }
                return nil
            },
            titlePlaces: places,
            fallbackTitle: legs[0].title,
            startDate: legs[0].startDate,
            endDate: legs.map(\.endDate).max() ?? legs[0].endDate,
            confidence: confidence
        )
    }


    // MARK: - Legacy chaining

    /// The grouping rows had before legs were placed (`PlannedLegResolver`):
    /// temporal adjacency within `chainGapSeconds`, split where a chain came
    /// home or a leg departs home anew, named by title routes against the
    /// names of home. Kept unchanged for a set of rows no scan has placed
    /// yet (a store from before placement); one placed row moves the set to
    /// `journeys`' home-to-home rule.
    private static func legacyJourneys(from legs: [Leg], homeNames: HomeNames) -> [PlannedJourney] {
        guard !legs.isEmpty else { return [] }

        // Memoized by the leg's dates: legs on the same dates share them.
        var homeKeysByDates: [ClosedRange<Date>: Set<String>] = [:]
        func homeKeys(_ leg: Leg) -> Set<String> {
            let dates = leg.startDate...max(leg.startDate, leg.endDate)
            if let cached = homeKeysByDates[dates] { return cached }
            let keys = homeNames.normalized(start: leg.startDate, end: leg.endDate)
            homeKeysByDates[dates] = keys
            return keys
        }
        let routesByTitle = Dictionary(uniqueKeysWithValues: Set(legs.map(\.title)).map { ($0, extractRoute(title: $0)) })

        // A `.low` leg may chain ONLY if it carries place evidence. Low legs
        // participating in chaining is allowed when supported by a place: a
        // low-confidence "Boat: Cephalonia" leg genuinely belongs to the journey;
        // but the discriminator has to be place evidence, not confidence.
        // Chaining is purely temporal for legs with no route text, and BOTH
        // split rules (`closedChainRejects`, `departsHomeAnew`) require
        // `extractRoute` to yield something, which a title like "Standup
        // check-in" never does. So a recurring meeting within 48 h of a real
        // trip would be absorbed into it, and because the merged journey takes
        // `max(confidence)` the card would still surface — with the junk row's
        // date and title, since identity comes from `chain[0]`. A placeless low
        // leg dropped here would only ever have formed a low-confidence
        // journey, which the caller filters out anyway, so nothing renderable
        // is lost.
        let chainable = legs.filter { leg in
            guard leg.confidence == .low else { return true }
            if !placeTokens(route: routesByTitle[leg.title]!, excludingHome: homeKeys(leg)).isEmpty { return true }
            let route = routesByTitle[leg.title]!
            return route.origin != nil || route.destination != nil
        }
        guard !chainable.isEmpty else { return [] }

        // Deterministic order: (startDate, endDate, uuid) is a strict total
        // order, so shuffled inputs produce identical journeys.
        let sorted = chainable.sorted {
            if $0.startDate != $1.startDate { return $0.startDate < $1.startDate }
            if $0.endDate != $1.endDate { return $0.endDate < $1.endDate }
            return $0.id.uuidString < $1.id.uuidString
        }

        var chains: [[Leg]] = []
        var current: [Leg] = [sorted[0]]
        var chainEnd = sorted[0].endDate
        var chainPlaces = placeTokens(route: routesByTitle[sorted[0].title]!, excludingHome: homeKeys(sorted[0]))
        var chainCameHome = isHomecoming(route: routesByTitle[sorted[0].title]!, homeNames: homeKeys(sorted[0]))

        for leg in sorted.dropFirst() {
            let withinGap = leg.startDate.timeIntervalSince(chainEnd) <= chainGapSeconds
            let legHomeKeys = homeKeys(leg)
            let legPlaces = placeTokens(route: routesByTitle[leg.title]!, excludingHome: legHomeKeys)
            let sharesPlace = !legPlaces.isDisjoint(with: chainPlaces)
            let referencesHome = isHomecoming(route: routesByTitle[leg.title]!, homeNames: legHomeKeys)
            let closedChainRejects = chainCameHome && !referencesHome && !sharesPlace
            let departsHomeAnew = departsHome(route: routesByTitle[leg.title]!, homeNames: legHomeKeys) && !sharesPlace

            if withinGap && !closedChainRejects && !departsHomeAnew {
                current.append(leg)
                chainEnd = max(chainEnd, leg.endDate)
                chainPlaces.formUnion(legPlaces)
                chainCameHome = chainCameHome || referencesHome
            } else {
                chains.append(current)
                current = [leg]
                chainEnd = leg.endDate
                chainPlaces = legPlaces
                chainCameHome = referencesHome
            }
        }
        chains.append(current)

        return chains.map { journey(from: $0, routesByTitle: routesByTitle, homeKeys: homeKeys) }
    }

    /// Normalized non-home place tokens a leg's title mentions (route origin
    /// + destination). Home names are excluded so "everything touches home"
    /// can't glue unrelated journeys together.
    private static func placeTokens(route: (origin: String?, destination: String?), excludingHome homeNames: Set<String>) -> Set<String> {
        var tokens = Set<String>()
        for place in [route.origin, route.destination].compactMap({ $0 }) {
            let key = normalized(place)
            if !key.isEmpty && !homeNames.contains(key) { tokens.insert(key) }
        }
        return tokens
    }

    /// The leg's extracted destination is a Home name — a return leg.
    private static func isHomecoming(route: (origin: String?, destination: String?), homeNames: Set<String>) -> Bool {
        guard let destination = route.destination else { return false }
        return homeNames.contains(normalized(destination))
    }

    /// The leg's extracted origin is a Home name — an outbound leg.
    private static func departsHome(route: (origin: String?, destination: String?), homeNames: Set<String>) -> Bool {
        guard let origin = route.origin else { return false }
        return homeNames.contains(normalized(origin))
    }

    private static func journey(
        from chain: [Leg], routesByTitle: [String: (origin: String?, destination: String?)],
        homeKeys: (Leg) -> Set<String>
    ) -> PlannedJourney {
        // The chain's origin: the first leg that names one ("Boat: … FROM
        // home port to Cephalonia"). A later leg whose destination equals it is the
        // return ticket, not another destination.
        let chainOrigin = chain
            .compactMap { routesByTitle[$0.title]!.origin }
            .map(normalized)
            .first

        var indexByKey: [String: Int] = [:]
        var destinationDescriptors: [(name: String, isTransit: Bool)] = []
        for leg in chain {
            guard let destination = routesByTitle[leg.title]!.destination else { continue }
            let key = normalized(destination)
            guard !key.isEmpty else { continue }
            // Return-leg exclusion: back to the chain's own origin, or to
            // a place that is home over this leg's dates.
            if key == chainOrigin || homeKeys(leg).contains(key) { continue }
            let isTransit = hasTransitPrefix(title: leg.title) || routesByTitle[leg.title]!.origin != nil
            if let existing = indexByKey[key] {
                // A ferry's route endpoint often precedes the stay event for
                // the same place ("Boat: … to Cephalonia" then "Trip to Cephalonia");
                // the stay sighting upgrades the descriptor so the place
                // still names the journey.
                if destinationDescriptors[existing].isTransit && !isTransit {
                    destinationDescriptors[existing] = (destination, false)
                }
            } else {
                indexByKey[key] = destinationDescriptors.count
                destinationDescriptors.append((destination, isTransit))
            }
        }
        // Stay-shaped legs ("Trip to Cephalonia") name the journey; transport
        // legs' destinations only step in when nothing else is available
        // (a boats-only itinerary).
        let stayDestinations = destinationDescriptors.filter { !$0.isTransit }.map(\.name)
        let destinations = stayDestinations.isEmpty
            ? destinationDescriptors.map(\.name)
            : stayDestinations

        let rank: [PlannedTripConfidence: Int] = [.low: 0, .medium: 1, .high: 2]
        let confidence = chain
            .map(\.confidence)
            .max { (rank[$0] ?? 0) < (rank[$1] ?? 0) } ?? .low

        return PlannedJourney(
            id: chain[0].id,
            legIDs: chain.map(\.id),
            destinations: destinations,
            titlePlaces: titlePlaces(chain: chain, chainOrigin: chainOrigin,
                                     routesByTitle: routesByTitle, homeKeys: homeKeys),
            fallbackTitle: chain[0].title,
            startDate: chain[0].startDate,
            endDate: chain.map(\.endDate).max() ?? chain[0].endDate,
            confidence: confidence
        )
    }

    // MARK: - Legacy naming

    /// The journey's confirmed names in visit order. A leg that goes back to
    /// the chain's origin or home names nothing, place or country; stay-shaped
    /// legs win over transport legs as for `destinations`; a country stays
    /// only when no named place lies in it.
    private static func titlePlaces(
        chain: [Leg], chainOrigin: String?,
        routesByTitle: [String: (origin: String?, destination: String?)],
        homeKeys: (Leg) -> Set<String>
    ) -> [PlannedJourney.TitlePlace] {
        var entries: [(place: PlannedJourney.TitlePlace, iso: String?, isTransit: Bool)] = []
        var indexByKey: [String: Int] = [:]
        for leg in chain {
            let route = routesByTitle[leg.title]!
            let home = homeKeys(leg)
            // Where the leg goes, by every account it gives: the title's
            // destination, the resolved locality and the location. Any one
            // at home or the origin makes it a return ("Flight: BA 456" at
            // Heathrow resolving to London), whatever it would name.
            let returnsHome = [route.destination, leg.resolvedLocality, leg.locationText]
                .compactMap { $0.map(normalized) }
                .contains { !$0.isEmpty && ($0 == chainOrigin || home.contains($0)) }
            if returnsHome { continue }
            guard let place = titlePlace(for: leg, destination: route.destination) else { continue }
            let key: String
            switch place {
            case .place(let name):
                // The name is the destination or the locality, both checked.
                key = normalized(name)
                if key.isEmpty { continue }
            case .country(let code):
                key = "country:" + code
            }
            let iso = leg.resolvedISOCountryCode?.uppercased()
            let isTransit = hasTransitPrefix(title: leg.title) || route.origin != nil
            if let existing = indexByKey[key] {
                if entries[existing].isTransit && !isTransit {
                    entries[existing] = (place, iso, false)
                }
            } else {
                indexByKey[key] = entries.count
                entries.append((place, iso, isTransit))
            }
        }
        let stays = entries.filter { !$0.isTransit }
        let chosen = stays.isEmpty ? entries : stays
        let placeCountries = Set(chosen.compactMap { entry -> String? in
            if case .place = entry.place { return entry.iso }
            return nil
        })
        return chosen.compactMap { entry in
            if case .country(let code) = entry.place, placeCountries.contains(code) { return nil }
            return entry.place
        }
    }

    /// What one leg can name, or nil before its forward-geocode resolves.
    /// In order of confidence:
    /// 1. the resolved locality, when the title's destination states it
    ///    ("Flight to Rome FCO" names Rome);
    /// 2. the title's destination, when it was itself the geocoded text (the
    ///    event has no location), so the geocoder accepted it as a place
    ///    ("Trip to Cephalonia");
    /// 3. the resolved locality, when the title or location states it
    ///    ("Sarah's wedding in Nafplio");
    /// 4. the resolved country: the geocoder found the place, but the event
    ///    never names it the same way (a hotel address).

    // MARK: - Naming

    /// The journey's names in visit order: where each leg takes the user and
    /// each stay away, minus connections (an arrival followed by another
    /// departure within `connectionSeconds`, unless the journey also stays
    /// there) and home. The place a return leg leaves from names the journey
    /// only when nothing else does: it is where the user was, usually a place
    /// already named. A country stays only when no named place lies in it.
    private static func titlePlaces(chain: [Moved], homeKeys: (Leg) -> Set<String>) -> [PlannedJourney.TitlePlace] {
        let stayKeys = Set(chain.filter { !$0.move.isTransport }.compactMap(\.move.nameKey))
        var connections = Set<Int>()
        for index in chain.indices where chain[index].move.isTransport && chain[index].move.to != .home {
            guard let next = chain[(index + 1)...].first(where: { $0.move.isTransport }) else { continue }
            let layover = next.leg.startDate.timeIntervalSince(chain[index].leg.endDate)
            if layover >= -60 * 60, layover <= connectionSeconds,
               !(chain[index].move.nameKey.map(stayKeys.contains) ?? false) {
                connections.insert(index)
            }
        }

        var entries: [(place: PlannedJourney.TitlePlace, key: String, iso: String?)] = []
        var returnEntries: [(place: PlannedJourney.TitlePlace, key: String, iso: String?)] = []
        for (index, moved) in chain.enumerated() {
            guard let name = moved.move.name, let key = moved.move.nameKey,
                  !connections.contains(index), !homeKeys(moved.leg).contains(key) else { continue }
            let entry = (place: name, key: key, iso: moved.move.iso)
            if moved.move.isTransport && moved.move.to == .home {
                if !returnEntries.contains(where: { $0.key == key }) { returnEntries.append(entry) }
            } else if !entries.contains(where: { $0.key == key }) {
                entries.append(entry)
            }
        }
        let chosen = entries.isEmpty ? returnEntries : entries
        let placeCountries = Set(chosen.compactMap { entry -> String? in
            if case .place = entry.place { return entry.iso }
            return nil
        })
        return chosen.compactMap { entry in
            if case .country(let code) = entry.place, placeCountries.contains(code) { return nil }
            return entry.place
        }
    }

    /// What one leg can name, or nil before its forward-geocode resolves.
    /// In order of confidence:
    /// 1. the resolved locality, when the title's destination states it
    ///    ("Flight to Rome FCO" names Rome);
    /// 2. the title's destination, when it was itself the geocoded text (the
    ///    event has no location), so the geocoder accepted it as a place
    ///    ("Trip to Cephalonia");
    /// 3. the resolved locality, when the title or location states it
    ///    ("Sarah's wedding in Nafplio");
    /// 4. the resolved country: the geocoder found the place, but the event
    ///    never names it the same way (a hotel address).
    static func titlePlace(for leg: Leg, destination: String?) -> PlannedJourney.TitlePlace? {
        let iso = leg.resolvedISOCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let locality = leg.resolvedLocality?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !iso.isEmpty || !locality.isEmpty else { return nil }
        let location = leg.locationText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !locality.isEmpty, let destination, containsPhrase(locality, in: destination) {
            return .place(locality)
        }
        if let destination, location.isEmpty {
            return .place(destination)
        }
        if !locality.isEmpty, containsPhrase(locality, in: leg.title) || containsPhrase(locality, in: location) {
            return .place(locality)
        }
        return iso.isEmpty ? nil : .country(iso)
    }

    /// Whether `text` contains `phrase` as whole words, case, accent and
    /// script folded ("Ρώμη" meets "Rome"; "York" is not in "New York").
    static func containsPhrase(_ phrase: String, in text: String) -> Bool {
        func tokens(_ value: String) -> [String] {
            TripTitleStore.normalizedPlaceName(value)
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
        }
        let wanted = tokens(phrase)
        let haystack = tokens(text)
        guard !wanted.isEmpty, wanted.count <= haystack.count else { return false }
        return (0...(haystack.count - wanted.count)).contains {
            Array(haystack[$0..<$0 + wanted.count]) == wanted
        }
    }

    // MARK: - Route extraction

    /// Transport-booking shapes whose "destination" is a route endpoint, not
    /// a stay: mode-prefixed titles and explicit "from A to B" routes.
    static func isTransitLeg(title: String) -> Bool {
        hasTransitPrefix(title: title) || extractRoute(title: title).origin != nil
    }

    private static func hasTransitPrefix(title: String) -> Bool {
        let lowercased = title.lowercased()
        return ["boat:", "ferry:", "train:", "bus:", "flight:"].contains(where: { lowercased.hasPrefix($0) })
    }

    /// Pulls (origin, destination) place text out of an event title.
    /// - "Boat: OPERATOR from Cephalonia to Lefkada" → ("Cephalonia", "Lefkada")
    /// - "Trip to Cephalonia" / "Flight to Rome" → (nil, "Cephalonia"/"Rome")
    /// - "Team standup" → (nil, nil)
    /// Free-text parsing is best-effort by nature: a vessel name in the
    /// "from" slot ("from VESSEL to home port") still yields the correct
    /// destination, and comes back here as the origin. Callers here only
    /// compare an origin with home's names and later destinations, which a
    /// vessel name does not match. Placement must not trust it: a placed
    /// return leg anchors at its origin, so a vessel name that geocodes
    /// would become a place of the trip. `CalendarLegReader`, which places
    /// legs, drops such an origin (`namesVehicle(_:beside:)`).
    static func extractRoute(title: String) -> (origin: String?, destination: String?) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)

        if let match = trimmed.firstMatch(of: fromToRegex) {
            return (cleanedPlace(String(match.1)), cleanedPlace(String(match.2)))
        }
        if let match = trimmed.firstMatch(of: toDestinationRegex) {
            return (nil, cleanedPlace(String(match.1)))
        }
        return (nil, nil)
    }

    /// "… from <origin> to <destination>" anywhere in the title. Lazy origin
    /// capture so "from A to B to C" splits at the FIRST "to".
    /// Stored once (a literal in a function is rebuilt per call); immutable,
    /// so shared across threads although `Regex` is not `Sendable`.
    nonisolated(unsafe) private static let fromToRegex: Regex<(Substring, Substring, Substring)> =
        /(?i)\bfrom\s+(.+?)\s+to\s+(.+)$/

    /// "<mode/booking word> to <destination>" title prefixes.
    nonisolated(unsafe) private static let toDestinationRegex: Regex<(Substring, Substring)> =
        /(?i)^(?:trip|flight|travel|drive|ferry|boat|train|bus|sail(?:ing)?)\s+to\s+(.+)$/

    /// The place part of a captured route endpoint: it ends where booking
    /// detail begins, at a bracket, a spaced dash or bar, "for", "with" or
    /// "via", or the first token with a digit (a flight number or time),
    /// and trailing airport codes go ("Rome FCO A3 650" → "Rome").
    static func cleanedPlace(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in [" (", " [", " | ", " - ", " \u{2013} ", " \u{2014} ", " \u{00B7} ", " for ", " with ", " via "] {
            if let range = text.range(of: marker, options: .caseInsensitive) {
                text = String(text[..<range.lowerBound])
            }
        }
        var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if let digit = words.firstIndex(where: containsDigit) {
            words = Array(words[..<digit])
        }
        while words.count > 1, let last = words.last,
              last.count == 3, last.allSatisfy({ $0.isASCII && $0.isUppercase }) {
            words.removeLast()
        }
        text = words.joined(separator: " ")
        while let last = text.last, ".,;:!?)".contains(last) {
            text.removeLast()
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(80))
    }

    /// Whether `word` has a decimal digit in any script ("BA117", "٣٠").
    /// Not `Character.isNumber`, which also holds for CJK numeral
    /// ideographs: the 京 of 東京 (Tokyo) is one.
    static func containsDigit(_ word: String) -> Bool {
        word.unicodeScalars.contains { $0.properties.numericType == .decimal }
    }

    /// Case- and diacritic-insensitive comparison key ("Lefkada" == "lefkada",
    /// "résumé" == "resume").
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}

// MARK: - Store inputs (app + widget)

extension PlannedTripChainer {

    /// Everything `nextJourney` reads from the store.
    nonisolated struct StoreInputs: Sendable, Equatable {
        let legs: [Leg]
        let homeNames: HomeNames
        let ongoingTripStartDates: [Date]
        /// The first instant a leg read here stops counting as current
        /// (`PlannedTrip.currentUntil()`), after which `nextJourney` may name
        /// another journey. nil with no legs.
        var nextLegExpiry: Date? = nil
    }

    /// The one read behind the Upcoming Trip widget and the Next Trip intent,
    /// so both name the same journey. Throws when any read fails: a failed
    /// Home read lets a return leg survive chaining and a failed ongoing-trip
    /// read un-suppresses a covered journey, so either would name a different
    /// journey than the app. Callers treat a throw as unavailable, not "none".
    nonisolated static func storeInputs(in context: ModelContext, now: Date) throws -> StoreInputs {
        let upcomingRaw = PlannedTripStatus.upcoming.rawValue
        let predicate = #Predicate<PlannedTrip> { $0.statusRaw == upcomingRaw }
        try WidgetStoreRead.check(.plannedTrips)
        let rows = try context.fetch(FetchDescriptor<PlannedTrip>(predicate: predicate))
        // Low-confidence legs ride along into chaining; `nextJourney` then
        // surfaces medium+ journeys only.
        let current = rows.filter { $0.currentUntil() >= now }
        let legs = current.map(Leg.init)
        // Home names let a return leg that only names the Home city end the
        // chain.
        try WidgetStoreRead.check(.homes)
        let homes = try context.fetch(FetchDescriptor<Home>())
        // A temporary home that has not ended at `now` names a return leg
        // like a Home, for the legs that overlap its dates. An ended one adds
        // nothing, so a later trip to that city keeps its name. Its read
        // shares the `.homes` checkpoint.
        let temporaryHomes = try context.fetch(FetchDescriptor<TemporaryHome>())
        let homeNames = HomeNames.from(homes: homes, temporaryHomes: temporaryHomes, now: now)
        // Like the app card, drop a started journey an ongoing trip covers.
        var ongoingDescriptor = FetchDescriptor<Trip>(predicate: #Predicate<Trip> { $0.isComplete == false })
        ongoingDescriptor.propertiesToFetch = [\.startDate]
        try WidgetStoreRead.check(.ongoingTrips)
        let ongoingTripStartDates = try context.fetch(ongoingDescriptor).map(\.startDate)
        return StoreInputs(
            legs: legs, homeNames: homeNames, ongoingTripStartDates: ongoingTripStartDates,
            nextLegExpiry: current.map { $0.currentUntil() }.min())
    }
}
