//
//  PlannedLegResolver.swift
//  TravelLog
//

import Foundation

/// Where one calendar event takes the user, decided from its reading
/// (`CalendarLegReader`) and the places its ends resolve to.
///
/// Each leg keeps ONE place, its anchor, in `PlannedTrip.resolved*`: the end
/// that lies away from home. An outbound flight anchors at where it lands; a
/// return flight, whose landing is home, anchors at where it leaves from, the
/// place the user is coming back from; a stay anchors at its venue. Which
/// side of the leg is home is stored as signal tags, so the chainer (app,
/// widget, Siri) assembles journeys from stored fields alone.
///
/// Home is measured, never named: an end within `homeRadiusKm` of the Home
/// active at the event's date is home ("MAD" is 13 km from a Madrid home,
/// "OSL" is not), so codes, airport addresses and other languages need no
/// name matching.
nonisolated enum PlannedLegResolver {

    // MARK: - Stored tags (in `PlannedTrip.signalsRaw`)

    typealias Tag = PlannedTripChainer.PlacementTag
    static let tagTransport = Tag.transport
    static let tagToHome = Tag.toHome
    static let tagToAway = Tag.toAway
    static let tagFromHome = Tag.fromHome
    static let tagFromAway = Tag.fromAway
    static let tagStayHome = Tag.stayHome
    static let tagStayAway = Tag.stayAway
    /// Every tag this type writes; a row carrying any of them was placed.
    static let placementTags = Tag.all

    /// An end this close to the active Home is home. Same threshold as the
    /// detector's far-from-home signal.
    static let homeRadiusKm = PlannedTripDetector.farFromHomeThresholdKm

    // MARK: - Inputs

    /// A resolved place with its distance from the Home active at the event.
    struct Place: Sendable, Equatable {
        let place: ForwardGeocodedPlace
        let distanceFromHomeKm: Double?
    }

    /// One text lookup's outcome, the geocoder's three cases.
    enum Lookup: Sendable, Equatable {
        case resolved(ForwardGeocodedPlace)
        /// The text names no place (validated rejection).
        case rejected
        /// Not decided now: offline, budget spent, cancelled.
        case unavailable
    }

    /// What resolving needs, injected so tests and the benchmark harness run
    /// the same code as the scan.
    struct Services: Sendable {
        /// A bundled airport as a place, offline; nil for an IATA city code.
        let airport: @Sendable (String) -> ForwardGeocodedPlace?
        /// Text to place: cache, offline city table, then (budget allowing)
        /// the network. `offlineOnly` restricts it to the city table.
        let lookup: @Sendable (_ text: String, _ offlineOnly: Bool) async -> Lookup
        /// The name a trip there would be titled by, the same layers real
        /// trips use (metro, island, locality); nil keeps the lookup's own.
        let titleName: @Sendable (_ latitude: Double, _ longitude: Double) async -> String?
        /// Distance from the Home active at `date`; nil with no Home.
        let homeDistanceKm: @Sendable (_ latitude: Double, _ longitude: Double, _ date: Date) -> Double?
    }

    // MARK: - Output

    struct Placement: Sendable, Equatable {
        /// The leg's place, or nil when no end resolved away from home.
        let anchor: Place?
        let tags: [String]
        /// Every lookup that was tried came back a validated rejection: the
        /// stored geography for this event should be cleared.
        let wasRejected: Bool
        /// Every lookup that was tried was answered (resolved or rejected),
        /// none put off by budget, network or cancellation: a placement with
        /// no anchor is then final, not merely unknown for now.
        var isDecided = true

        /// The distance the detector should score this event with: a stay's
        /// venue, a leg's away end. A transport leg's home end is not
        /// evidence against it.
        var scoringDistanceKm: Double? { anchor?.distanceFromHomeKm }
    }

    // MARK: - Resolve

    static func place(
        _ reading: CalendarLegReading,
        startDate: Date,
        services: Services
    ) async -> Placement {
        guard !reading.isNotUsersTravel else { return Placement(anchor: nil, tags: [], wasRejected: false) }

        var rejected = 0, attempted = 0, unanswered = 0
        func resolve(_ endpoint: CalendarLegReading.Endpoint?, offlineOnly: Bool = false) async -> Place? {
            guard let endpoint else { return nil }
            var place: ForwardGeocodedPlace?
            if let code = endpoint.airportCode { place = services.airport(code) }
            // An IATA city code ("LON") is the city it names, looked up as written.
            let written = endpoint.text ?? endpoint.airportCode.flatMap { CalendarLegReader.cityCodes[$0] }
            if place == nil, let text = written, !text.isEmpty {
                attempted += 1
                switch await services.lookup(text, offlineOnly) {
                case .resolved(let hit): place = hit
                case .rejected: rejected += 1
                case .unavailable: unanswered += 1
                }
            }
            guard let place else { return nil }
            let named = await services.titleName(place.latitude, place.longitude)
            let titled = ForwardGeocodedPlace(
                latitude: place.latitude, longitude: place.longitude,
                locality: named ?? place.locality, country: place.country, isoCountryCode: place.isoCountryCode)
            return Place(place: titled,
                         distanceFromHomeKm: services.homeDistanceKm(place.latitude, place.longitude, startDate))
        }

        guard reading.isTransport else {
            let venue = await resolve(reading.placeText.map { CalendarLegReading.Endpoint(text: $0, airportCode: nil) },
                                      offlineOnly: reading.placeIsBareTitle)
            guard let venue else {
                return Placement(anchor: nil, tags: [], wasRejected: attempted > 0 && rejected == attempted,
                                 isDecided: unanswered == 0)
            }
            // A stay keeps its venue near home too: the tag decides how it
            // chains, while the place stays evidence (the tie-breaker's home
            // veto judges it against the real home area, far smaller than
            // `homeRadiusKm`).
            return Placement(anchor: venue, tags: [isHome(venue) ? tagStayHome : tagStayAway],
                             wasRejected: false, isDecided: true)
        }

        let unansweredBefore = unanswered
        let destination = await resolve(reading.destination)
        // A written destination whose lookup was put off leaves the leg's
        // sides unknown for now: its departure is not the place it goes to
        // ("Flight to <home>" at "JFK" is a return, not a trip to New York),
        // so nothing is anchored, and the scan keeps the row as it was until
        // a later scan answers the lookup. A transport leg still scores as one.
        if destination == nil, unanswered > unansweredBefore {
            return Placement(anchor: nil, tags: reading.mode == .unspecified ? [] : [tagTransport],
                             wasRejected: false, isDecided: false)
        }
        // The departure matters for which side is home; resolve it whenever
        // the destination did not settle the leg on its own (a code is free).
        var origin = await resolve(reading.origin)
        // A departure that lands where the leg arrives is the destination
        // written twice ("新幹線 東京 → Nagoya" at "Nagoya"), not a second end.
        if let from = origin, let to = destination,
           distanceKm(from.place, to.place) < sameEndKm {
            origin = nil
        }
        // An arrow between two names is a route only when both are places;
        // a return home needs only its own words.
        if reading.mode == .unspecified, !reading.goesHome, destination == nil || origin == nil {
            return Placement(anchor: nil, tags: [], wasRejected: false, isDecided: unanswered == 0)
        }
        var tags = [tagTransport]
        if let destination {
            tags.append(isHome(destination) ? tagToHome : tagToAway)
        } else if reading.goesHome {
            tags.append(tagToHome)
        }
        if let origin { tags.append(isHome(origin) ? tagFromHome : tagFromAway) }

        let anchor: Place?
        if let destination, !isHome(destination) {
            anchor = destination
        } else if let origin, !isHome(origin) {
            // Coming home, or a leg whose destination is unknown: the place
            // it leaves from is where the user was.
            anchor = origin
        } else {
            anchor = nil
        }
        let nothingResolved = destination == nil && origin == nil
        return Placement(anchor: anchor, tags: tags,
                         wasRejected: nothingResolved && attempted > 0 && rejected == attempted,
                         isDecided: unanswered == 0)
    }

    /// Two ends closer than this are one place.
    static let sameEndKm: Double = 30

    static func distanceKm(_ a: ForwardGeocodedPlace, _ b: ForwardGeocodedPlace) -> Double {
        let radians = Double.pi / 180
        let dLat = (b.latitude - a.latitude) * radians, dLon = (b.longitude - a.longitude) * radians
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(a.latitude * radians) * cos(b.latitude * radians) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * 6371 * asin(min(1, sqrt(h)))
    }

    /// Home when the Home active at the event is within the radius. With no
    /// Home on record, nothing is home.
    static func isHome(_ place: Place) -> Bool {
        guard let km = place.distanceFromHomeKm else { return false }
        return km < homeRadiusKm
    }
}
