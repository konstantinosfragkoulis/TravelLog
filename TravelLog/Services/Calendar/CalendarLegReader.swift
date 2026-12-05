//
//  CalendarLegReader.swift
//  TravelLog
//

import Foundation

/// What one calendar event says about where the user goes, read from its
/// title and location; the notes count only for a flight number on an
/// event whose title does not read as a stay. Pure; no geocoding.
///
/// A transport event (a flight, train, ferry, bus or drive) has two ends. Its
/// title usually names where it goes, and its location is where it leaves
/// from: Gmail writes "Flight to Oslo (SK 4417)" at "Madrid MAD", and a
/// location picked in Apple Maps for a flight is the departure airport's
/// address. So a transport event's location is its departure, never its
/// destination. A stay (a hotel, a rental, an all-day "Trip to Cephalonia",
/// a wedding in another town) has one place: its venue.
nonisolated struct CalendarLegReading: Sendable, Equatable {

    enum Mode: String, Sendable, Equatable {
        case flight, train, ferry, bus, car
        /// A route written with an arrow and no mode ("Rome → Milan").
        /// Weak on its own: it counts only when both ends are real places.
        case unspecified
    }

    /// One end of a transport leg, as the event writes it.
    struct Endpoint: Sendable, Equatable {
        /// The place as written ("London", "Calden International Airport,
        /// 100 00 Mirrow"), nil when only a code is given.
        let text: String?
        /// An airport (or IATA city) code the bundled table knows.
        let airportCode: String?

        var isEmpty: Bool { (text ?? "").isEmpty && airportCode == nil }
    }

    /// nil for a stay or any event that is not a journey between two places.
    let mode: Mode?
    let origin: Endpoint?
    let destination: Endpoint?
    /// A stay's place: its location, else the place its title names.
    let placeText: String?
    /// `placeText` is the whole title of an all-day block ("Cephalonia"):
    /// only the offline city table may accept it, never a map search that
    /// would find a shop called "Spring Break".
    let placeIsBareTitle: Bool
    /// Someone else's travel, or travel the title says was cancelled
    /// ("Pick up Maria (A3 603)", "Dad's flight to Berlin").
    let isNotUsersTravel: Bool
    /// A leg whose title says it returns home without naming home ("Flight
    /// home", "Rückflug", "Voo de volta"). Set only when no destination is
    /// written.
    var goesHome = false

    var isTransport: Bool { mode != nil }
}

nonisolated enum CalendarLegReader {

    /// Reads one event. `isAirportCode` answers whether a three-letter code
    /// is a bundled airport with scheduled service (or an IATA city code):
    /// a capitalised word like "THE" or "NEW" never becomes an airport.
    static func read(
        _ snapshot: CalendarEventSnapshot,
        isAirportCode: (String) -> Bool
    ) -> CalendarLegReading {
        let title = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = snapshot.locationText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notUsers = isNotUsersTravel(title: title)
        let mode = transportMode(title: title, snapshot: snapshot, isAirportCode: isAirportCode)

        guard let mode else {
            let stay = stayPlace(title: title, location: location, snapshot: snapshot)
            return CalendarLegReading(
                mode: nil, origin: nil, destination: nil,
                placeText: stay?.text, placeIsBareTitle: stay?.isBareTitle ?? false,
                isNotUsersTravel: notUsers)
        }

        var parsed = route(inTitle: title, isTransport: true, isAirportCode: isAirportCode)
        // A title origin that is the vessel's name, or the destination
        // written again ("from JFK to JFK"), says nothing about where the
        // leg leaves from.
        if namesVehicle(parsed.origin, beside: parsed.destination) || sameEnd(parsed.origin, parsed.destination) {
            parsed.origin = nil
        }
        // The location is the departure: it fills the origin the title left
        // out, and stands for nothing else. A location that repeats the
        // destination ("Flight to Nice" at "Nice") is where the leg goes.
        // Where the title names its origin, the title wins: the location
        // lends it an airport code only when the two share a name ("from
        // Mirrow to Oslo" at "Mirrow MAD", "London Heathrow" at "Heathrow
        // Airport (LHR)"), never at another city's airport.
        if let location, !location.isEmpty, !repeatsDestination(location, parsed.destination) {
            let fromLocation = endpoint(fromLocation: location, isAirportCode: isAirportCode)
            if parsed.origin == nil || parsed.origin?.isEmpty == true {
                parsed.origin = fromLocation
            } else if parsed.origin?.airportCode == nil, let code = fromLocation.airportCode,
                      parsed.destination?.airportCode != code,
                      let text = parsed.origin?.text, sharesName(text, location) {
                parsed.origin = CalendarLegReading.Endpoint(text: parsed.origin?.text, airportCode: code)
            }
        }
        // A title that names only codes ("Flight BA 117 · LHR") or one bare
        // code: the code that is not the departure is where the leg goes.
        if parsed.destination == nil {
            let codes = airportCodes(in: title, isAirportCode: isAirportCode)
                .filter { $0 != parsed.origin?.airportCode }
            if codes.count == 1 {
                parsed.destination = CalendarLegReading.Endpoint(text: nil, airportCode: codes[0])
            }
        }
        var reading = CalendarLegReading(
            mode: mode, origin: parsed.origin, destination: parsed.destination,
            placeText: nil, placeIsBareTitle: false, isNotUsersTravel: notUsers)
        reading.goesHome = parsed.destination == nil && saysReturnHome(title)
        return reading
    }

    /// Whether a route's origin is the vessel or train it travels on, not a
    /// place: a ferry booking writes "Boat: <operator> from SEA STAR to Port
    /// Elara", the ship's name in capitals where the port belongs. An origin
    /// written wholly in capitals beside a destination in ordinary case is
    /// such a name. Feeds that write both ends in capitals ("ATHENS -
    /// LONDON", "PARIS CDG → NEW YORK JFK") keep both, and so does a bare
    /// code ("JFK"), which carries no text. A return leg anchors at its
    /// origin, so a vessel name that geocodes would otherwise name the trip.
    static func namesVehicle(
        _ origin: CalendarLegReading.Endpoint?, beside destination: CalendarLegReading.Endpoint?
    ) -> Bool {
        guard let origin = origin?.text, let destination = destination?.text else { return false }
        let words = origin.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 2 }
        let shouted = !words.isEmpty && words.allSatisfy { word in
            word.contains(where: \.isCased) && !word.contains(where: \.isLowercase)
        }
        return shouted && destination.contains(where: \.isLowercase)
    }

    /// Whether two texts share a word of three letters or more, case,
    /// accent and script folded.
    static func sharesName(_ a: String, _ b: String) -> Bool {
        func words(_ text: String) -> Set<String> {
            Set(TripTitleStore.normalizedPlaceName(text)
                .split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }.map(String.init))
        }
        return !words(a).isDisjoint(with: words(b))
    }

    /// Whether a route's two ends are written the same: one code, or one
    /// name, at both.
    static func sameEnd(_ origin: CalendarLegReading.Endpoint?, _ destination: CalendarLegReading.Endpoint?) -> Bool {
        guard let origin, let destination, !origin.isEmpty else { return false }
        if let code = origin.airportCode, code == destination.airportCode { return true }
        guard origin.airportCode == nil, destination.airportCode == nil, let from = origin.text,
              let to = destination.text else { return false }
        let key = PlannedTripChainer.normalized(from)
        return !key.isEmpty && key == PlannedTripChainer.normalized(to)
    }

    /// Whether a transport event's location names the place its title goes
    /// to: the same words, or one containing the other ("Paris" and "Paris,
    /// France"). Script-different spellings are left to the resolver, which
    /// drops a departure that lands where the leg arrives.
    static func repeatsDestination(_ location: String, _ destination: CalendarLegReading.Endpoint?) -> Bool {
        guard let text = destination?.text, !text.isEmpty else { return false }
        let place = PlannedTripChainer.normalized(text)
        let first = location.split(whereSeparator: { $0 == "," || $0.isNewline }).first.map(String.init) ?? location
        let written = PlannedTripChainer.normalized(first)
        return written == place || written.hasPrefix(place + " ") || place.hasPrefix(written + " ")
    }

    // MARK: - Going home

    /// Titles that say a leg heads home: "<mode> home" in English, and the
    /// single words or phrases other languages use for a return trip.
    private static let homeWords: Set<String> = ["home", "homeward", "homebound"]
    private static let homeLeadWords: Set<String> = [
        "flight", "fly", "flying", "train", "drive", "driving", "ferry", "bus", "back", "heading", "head",
        "going", "travel", "trip", "journey", "return", "returning",
    ]
    static let returnPhrases: [String] = [
        "return flight", "flight back", "fly back", "flying back", "back home", "return trip", "return train",
        "train back", "ferry back", "rückflug", "heimflug", "heimreise", "rückreise", "rückfahrt",
        "vuelo de vuelta", "vuelo de regreso", "viaje de regreso", "voo de volta", "voo de regresso",
        "viagem de volta", "regresso", "vol retour", "vol de retour", "retour", "volo di ritorno",
        "viaggio di ritorno", "πτήση επιστροφής", "πτηση επιστροφης", "επιστροφή", "επιστροφη",
        "terugvlucht", "terugreis", "hemresa", "hjemreise", "powrót", "dönüş", "回程", "返程", "帰り", "帰国",
        "귀국", "귀가", "العودة", "عودة",
    ]

    static func saysReturnHome(_ title: String) -> Bool {
        let lower = title.lowercased()
        let words = wordTokens(lower)
        // "Flight home", "Heading back home"; never "Work from home".
        if let last = words.last, homeWords.contains(last), words.count >= 2,
           homeLeadWords.contains(words[words.count - 2]) { return true }
        if substringReturnPhrases.contains(where: { lower.contains($0) }) { return true }
        return lower.range(of: delimitedReturnPhrasePattern, options: .regularExpression) != nil
    }

    /// The return phrases of scripts written without spaces, matched as substrings.
    private static let substringReturnPhrases = returnPhrases.filter {
        $0.unicodeScalars.first.map(isCJKOrArabic) == true
    }

    /// Every other return phrase in one alternation between non-letters: it
    /// matches exactly when one phrase's own `(^|[^\p{L}])phrase($|[^\p{L}])`
    /// does. It stays a `String.range(of:options:)` search: that call rejects a
    /// match that ends inside a composed character (a phrase followed by a
    /// combining mark) and searches on, where `NSRegularExpression` would not.
    private static let delimitedReturnPhrasePattern = "(^|[^\\p{L}])(?:"
        + returnPhrases.filter { $0.unicodeScalars.first.map(isCJKOrArabic) != true }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        + ")($|[^\\p{L}])"

    /// Scripts written without spaces between words (and Arabic, whose
    /// prefixes attach to words): matched as substrings.
    static func isCJKOrArabic(_ scalar: Unicode.Scalar) -> Bool {
        (0x0600...0x06FF).contains(scalar.value) || (0x3000...0x9FFF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value)
    }

    // MARK: - IATA city codes

    /// IATA metropolitan codes, which name a city with several airports
    /// ("LON", "NYC") and appear in bookings like airport codes. Public and
    /// fixed; a code that is also an airport's own (SHA, BER) is left out.
    /// Each maps to the city as written, resolved like any written place.
    static let cityCodes: [String: String] = [
        "LON": "London, United Kingdom", "PAR": "Paris, France", "MIL": "Milan, Italy",
        "ROM": "Rome, Italy", "STO": "Stockholm, Sweden", "MOW": "Moscow, Russia",
        "BUH": "Bucharest, Romania", "REK": "Reykjavik, Iceland", "NYC": "New York, United States",
        "WAS": "Washington, United States", "CHI": "Chicago, United States", "DTT": "Detroit, United States",
        "YTO": "Toronto, Canada", "YMQ": "Montreal, Canada", "BUE": "Buenos Aires, Argentina",
        "SAO": "São Paulo, Brazil", "RIO": "Rio de Janeiro, Brazil", "TYO": "Tokyo, Japan",
        "OSA": "Osaka, Japan", "SPK": "Sapporo, Japan", "SEL": "Seoul, South Korea",
        "BJS": "Beijing, China", "JKT": "Jakarta, Indonesia",
    ]

    // MARK: - Someone else's travel

    /// First words that make a travel event an errand around someone else's
    /// trip: "Pick up Maria, A3 603", "Meet Dad at the airport".
    private static let errandFirstWords: Set<String> = [
        "pick", "pickup", "collect", "fetch", "meet", "welcome", "drop", "dropoff", "greet",
    ]

    /// Second words that make "<someone> arrives" a guest's arrival.
    private static let guestVerbs: Set<String> = [
        "arrives", "arrive", "arriving", "lands", "landing", "land", "visits", "visiting",
        "comes", "coming", "flies", "flying", "leaves", "departs",
    ]

    private static let travelNouns: Set<String> = [
        "flight", "flights", "trip", "train", "ferry", "plane", "arrival", "departure", "travel", "journey",
    ]

    private static let cancelWords: Set<String> = ["cancelled", "canceled", "cancellation"]

    /// Other people whose travel lands in the user's calendar.
    private static let otherTravellers: Set<String> = [
        "colleague", "colleagues", "coworker", "coworkers", "client", "clients", "guest", "guests",
        "visitor", "visitors", "boss", "customer", "customers", "candidate", "speaker", "speakers",
    ]

    /// Words after "for" that keep a booking the user's own ("Flight for work").
    private static let ownBookingWords: Set<String> = [
        "me", "us", "myself", "work", "business", "the", "a", "an", "my", "our", "two", "2", "three",
        "conference", "meeting", "vacation", "holiday", "holidays", "weekend", "wedding",
    ]
    private static let bookingNouns: Set<String> = [
        "booking", "bookings", "ticket", "tickets", "reservation", "reservations", "hotel", "flight",
        "flights", "train", "seat", "seats",
    ]

    /// Someone else's travel, or travel the title says is cancelled. Exact
    /// word tests on the title only.
    static func isNotUsersTravel(title: String) -> Bool {
        let words = title.lowercased()
            .split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "\u{2019}" })
            .map(String.init)
        guard let first = words.first else { return false }
        let bare = words.map { $0.replacingOccurrences(of: "\u{2019}", with: "'") }
        if bare.contains(where: { cancelWords.contains($0) }) { return true }
        if errandFirstWords.contains(first) { return true }
        // "Colleague flight to conference", "Guests' train"; never "Client
        // site", which is not travel at all.
        if bare.contains(where: { otherTravellers.contains($0.replacingOccurrences(of: "'", with: "")) }),
           bare.contains(where: { travelNouns.contains($0) || bookingNouns.contains($0) }) { return true }
        // "Booking for Dev", "tickets for mum": a booking made for someone else.
        for index in bare.indices.dropLast() where bare[index] == "for" && index > 0
            && bookingNouns.contains(bare[index - 1]) && !ownBookingWords.contains(bare[index + 1]) {
            return true
        }
        // "Maria's flight", "Dad's trip to Berlin".
        for (index, word) in bare.enumerated() where word.hasSuffix("'s") && index + 1 < bare.count {
            if travelNouns.contains(bare[index + 1]) { return true }
        }
        // "Mom arrives", "Guests landing": a non-travel first word, then a
        // guest's verb. "Arrive London" starts with the verb and "I'm flying
        // to London" with the user, so both are the user's.
        if words.count >= 2, guestVerbs.contains(bare[1]), !travelNouns.contains(first),
           !guestVerbs.contains(first), !firstPersonWords.contains(bare[0]) {
            return true
        }
        return false
    }

    /// First words that make the user the one travelling ("We land at 9").
    private static let firstPersonWords: Set<String> = [
        "i", "i'm", "im", "i'll", "we", "we're", "we'll", "my", "our",
    ]

    // MARK: - Mode

    /// Whole-word cues per mode, in the languages Gmail and the main travel
    /// apps write event titles in.
    private static let flightWords: Set<String> = [
        "flight", "flights", "fly", "flying", "airline", "boarding",
        "πτήση", "πτηση", "vuelo", "flug", "vol", "volo", "voo", "vlucht", "uçuş", "uçuşu", "uçuşum", "ucus", "ucusu",
        "uçak", "uçağı", "рейс", "lot", "طيران", "الطيران",
        "フライト", "航班", "비행기", "항공편",
    ]
    private static let trainWords: Set<String> = [
        "train", "trains", "rail", "railway", "eurostar", "tgv", "shinkansen", "amtrak", "intercity",
        "nightjet", "railjet", "frecciarossa", "ouigo", "avlo", "thalys", "sleeper", "zug", "tren", "treno",
        "trein", "τρένο", "τρενο", "comboio", "pociąg", "新幹線", "列車",
    ]
    private static let ferryWords: Set<String> = [
        "ferry", "ferries", "boat", "catamaran", "hydrofoil", "sailing", "fähre", "traghetto", "ferri",
        "barco", "bateau", "πλοίο", "πλοιο", "καράβι", "feribot",
    ]
    private static let busWords: Set<String> = [
        "bus", "coach", "flixbus", "autobus", "autobús", "λεωφορείο", "λεωφορειο", "otobüs",
    ]
    private static let carWords: Set<String> = ["drive", "driving", "roadtrip"]

    private static let modePrefixes: [(String, CalendarLegReading.Mode)] = [
        ("flight:", .flight), ("boat:", .ferry), ("ferry:", .ferry), ("train:", .train), ("bus:", .bus),
    ]

    static func transportMode(
        title: String, snapshot: CalendarEventSnapshot, isAirportCode: (String) -> Bool
    ) -> CalendarLegReading.Mode? {
        let lower = title.lowercased()
        for (prefix, mode) in modePrefixes where lower.hasPrefix(prefix) { return mode }
        // A flight number in the notes alone never turns a stay into a leg:
        // "Hotel: Harbour Inn" noting "Inbound flight BA 631" is the hotel.
        if let match = PlannedTripDetector.flightCodeMatch(in: snapshot),
           match.field != .notes || !readsAsStay(title) { return .flight }
        let words = Set(wordTokens(lower))
        func mentions(_ set: Set<String>) -> Bool {
            !words.isDisjoint(with: set)
                || set.contains { $0.unicodeScalars.first.map(isCJKOrArabic) == true && lower.contains($0) }
        }
        if title.contains("\u{2708}") || mentions(flightWords) { return .flight }
        if let (_, mode) = modeEmoji.first(where: { title.contains($0.0) }) { return mode }
        if mentions(trainWords) { return .train }
        if mentions(ferryWords) { return .ferry }
        if mentions(busWords) { return .bus }
        if let pair = airportCodePair(in: title, isAirportCode: isAirportCode),
           codePairStandsAlone(pair, in: title) { return .flight }
        if !words.isDisjoint(with: carWords) || lower.contains("road trip") {
            // A drive is a leg only when the title routes it ("Drive to Porto").
            let routed = route(inTitle: title, isTransport: true, isAirportCode: isAirportCode)
            return routed.destination == nil ? nil : .car
        }
        // "Rome → Milan": an arrow between two short place-like sides.
        if let routed = arrowRoute(title), routed.0.count <= 40, routed.1.count <= 40 {
            return .unspecified
        }
        // "Rückflug", "رحلة العودة": a return that names no vehicle.
        if saysReturnHome(title) { return .unspecified }
        // "QR 2501 Amsterdam – Chicago": a leading flight number, then one
        // dash between two names (an airline app's title).
        if title.contains(Patterns.leadingFlightNumber),
           [" - ", " \u{2013} ", " \u{2014} "].filter({ title.contains($0) }).count == 1 {
            return .unspecified
        }
        return nil
    }

    // MARK: - Route

    /// The two sides of a title made of one arrow between two names, each
    /// side free of digits and of more than four words.
    private static func arrowRoute(_ title: String) -> (String, String)? {
        var text = title
        for arrow in arrows where !arrow.hasPrefix("\u{2708}") { text = text.replacingOccurrences(of: arrow, with: "\u{2192}") }
        let sides = text.components(separatedBy: "\u{2192}").map { $0.trimmingCharacters(in: .whitespaces) }
        guard sides.count == 2, !sides[0].isEmpty, !sides[1].isEmpty else { return nil }
        for side in sides {
            let words = side.split(separator: " ")
            guard words.count <= 4, !containsDigitWord(side), side.contains(where: \.isLetter) else { return nil }
        }
        return (sides[0], sides[1])
    }

    private static func containsDigitWord(_ text: String) -> Bool {
        text.split(separator: " ").contains { PlannedTripChainer.containsDigit(String($0)) }
    }

    struct Route: Equatable {
        var origin: CalendarLegReading.Endpoint?
        var destination: CalendarLegReading.Endpoint?
    }

    /// Connector words: "from X to Y" and "<flight> to Y" in the languages
    /// above. Matched as whole words.
    private static let fromWords = ["from", "de", "desde", "von", "da", "van", "από", "απο", "du", "z"]
    private static let toWords = ["to", "a", "à", "nach", "naar", "para", "per", "pour", "vers", "προς", "για", "do", "إلى", "الى", "→"]

    /// Arrow-like separators, normalised to one arrow.
    private static let arrows = ["\u{2192}", "->", "\u{27F6}", "\u{2794}", "\u{27A1}\u{FE0F}", "\u{27A1}",
                                 "\u{21D2}", "\u{00BB}", "=>", "\u{2708}\u{FE0F}", "\u{2708}"]
        + modeEmoji.map(\.0)

    /// Vehicle emoji that mark a leg the way "✈" does ("🚆 Vienna"). The car
    /// is left out: "🚗 Florence" is as often the stay as the drive.
    private static let modeEmoji: [(String, CalendarLegReading.Mode)] = [
        ("\u{1F686}", .train), ("\u{1F684}", .train), ("\u{1F685}", .train), ("\u{1F682}", .train),
        ("\u{1F683}", .train), ("\u{1F68A}", .train), ("\u{26F4}\u{FE0F}", .ferry), ("\u{26F4}", .ferry),
        ("\u{1F6F3}\u{FE0F}", .ferry), ("\u{1F6F3}", .ferry), ("\u{1F6A2}", .ferry), ("\u{1F68C}", .bus),
        ("\u{1F68D}", .bus),
    ]

    static func route(
        inTitle rawTitle: String, isTransport: Bool, isAirportCode: (String) -> Bool
    ) -> Route {
        var title = rawTitle
        for arrow in arrows { title = title.replacingOccurrences(of: arrow, with: " \u{2192} ") }
        title = title.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)

        // 1. "... from X to Y" (and the same in other languages after a mode word).
        if let match = title.firstMatch(of: Patterns.fromTo) {
            return Route(origin: endpoint(fromRouteText: String(match.1), isAirportCode: isAirportCode),
                         destination: endpoint(fromRouteText: String(match.2), isAirportCode: isAirportCode))
        }
        if isTransport, let localized = localizedFromTo(title, isAirportCode: isAirportCode) {
            return localized
        }
        // 2. Arrows: "ATH → LHR", "Madrid → Oslo", "✈ London" (a leading
        // arrow or plane is decoration, not a separator). With several, the
        // first part leaves and the last arrives ("ATH → FRA → JFK").
        if title.contains("\u{2192}") {
            let parts = title.components(separatedBy: "\u{2192}")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let sides = parts.first == "" ? Array(parts.dropFirst()) : parts
            let right = sides.count > 1 ? sides[sides.count - 1] : (sides.first ?? "")
            let left = sides.count > 1 ? sides[0] : ""
            let destination = endpoint(fromRouteText: right, isAirportCode: isAirportCode)
            let origin = left.isEmpty ? nil : endpoint(fromRouteText: lastPlaceChunk(of: left), isAirportCode: isAirportCode)
            if sides.count > 1, !(destination?.isEmpty ?? true) {
                return Route(origin: (origin?.isEmpty ?? true) ? nil : origin, destination: destination)
            }
            if sides.count == 1, parts.first == "" {
                // "✈ London", "✈ LHR → …" handled above: one side after a leading mark.
                let inner = route(inTitle: right, isTransport: isTransport, isAirportCode: isAirportCode)
                if inner.destination != nil { return inner }
                if let destination, !destination.isEmpty, destination.airportCode != nil || isTransport {
                    return Route(origin: nil, destination: destination)
                }
            }
        }
        // 3. Two airport codes: "ATH-LHR", "ATH to LHR", "(ATH) - (LHR)".
        if let pair = airportCodePair(in: title, isAirportCode: isAirportCode),
           isTransport || codePairStandsAlone(pair, in: title) {
            return Route(origin: CalendarLegReading.Endpoint(text: nil, airportCode: pair.0),
                         destination: CalendarLegReading.Endpoint(text: nil, airportCode: pair.1))
        }
        // 4. "X to Y" on a transport event: "SK4417 Madrid to Oslo".
        if isTransport, let match = title.firstMatch(of: Patterns.originToDestination) {
            let origin = endpoint(fromRouteText: lastPlaceChunk(of: String(match.1)), isAirportCode: isAirportCode)
            let destination = endpoint(fromRouteText: String(match.2), isAirportCode: isAirportCode)
            if !(destination?.isEmpty ?? true) {
                return Route(origin: (origin?.isEmpty ?? true) ? nil : origin, destination: destination)
            }
        }
        // 5. "<trip or mode word> to Y", in English and after a localized mode word.
        if let match = title.firstMatch(of: Patterns.modeToDestination) {
            return Route(origin: nil, destination: endpoint(fromRouteText: String(match.1), isAirportCode: isAirportCode))
        }
        if isTransport, let match = title.firstMatch(of: Patterns.toDestination) {
            return Route(origin: nil, destination: endpoint(fromRouteText: String(match.1), isAirportCode: isAirportCode))
        }
        if isTransport, let destination = localizedTo(title, isAirportCode: isAirportCode) {
            return Route(origin: nil, destination: destination)
        }
        // 8. Destination by a suffix or prefix in languages that mark it on
        // the name: "パリ行き", "파리행", "飞往巴黎", "Paris uçuşu".
        if isTransport, let match = title.firstMatch(of: Patterns.markedDestination) {
            let name = match.1 ?? match.2 ?? match.3 ?? match.4
            if let name, let destination = endpoint(fromRouteText: String(name), isAirportCode: isAirportCode) {
                return Route(origin: nil, destination: destination)
            }
        }
        // 9. "<code> Nice – Porto", "Train Rome - Milan (FR 9512)": one
        // dash between two places on a transport event.
        if isTransport {
            let dashes = [" - ", " \u{2013} ", " \u{2014} "]
            let found = dashes.compactMap { dash in title.range(of: dash).map { (dash, $0) } }
            if found.count == 1, let (dash, range) = found.first, title.components(separatedBy: dash).count == 2 {
                let right = String(title[range.upperBound...])
                if right.first?.isLetter == true,
                   let destination = endpoint(fromRouteText: right, isAirportCode: isAirportCode), !destination.isEmpty {
                    let origin = endpoint(fromRouteText: lastPlaceChunk(of: String(title[..<range.lowerBound])),
                                          isAirportCode: isAirportCode)
                    return Route(origin: (origin?.isEmpty ?? true) ? nil : origin, destination: destination)
                }
            }
        }
        return Route(origin: nil, destination: nil)
    }

    /// "Vuelo de Madrid a Lisboa", "Flug von Berlin nach Wien", "Πτήση από Αθήνα προς Λονδίνο".
    private static func localizedFromTo(_ title: String, isAirportCode: (String) -> Bool) -> Route? {
        let tokens = title.split(separator: " ").map(String.init)
        let lower = tokens.map { $0.lowercased() }
        guard let fromIndex = lower.firstIndex(where: { fromWords.contains($0) }),
              let toIndex = lower[(fromIndex + 1)...].firstIndex(where: { toWords.contains($0) }),
              toIndex > fromIndex + 1, toIndex + 1 < tokens.count else { return nil }
        // The connector must follow a mode word or a flight code, not
        // ordinary prose ("Cena de empresa a las 9").
        let before = lower[..<fromIndex]
        guard before.contains(where: { isModeToken($0) }) else { return nil }
        let origin = endpoint(fromRouteText: tokens[(fromIndex + 1)..<toIndex].joined(separator: " "),
                              isAirportCode: isAirportCode)
        let destination = endpoint(fromRouteText: tokens[(toIndex + 1)...].joined(separator: " "),
                                   isAirportCode: isAirportCode)
        guard let destination, !destination.isEmpty else { return nil }
        return Route(origin: (origin?.isEmpty ?? true) ? nil : origin, destination: destination)
    }

    /// "Vuelo a Madrid (IB 3101)", "Flug nach Berlin", "Πτήση προς Λονδίνο".
    private static func localizedTo(_ title: String, isAirportCode: (String) -> Bool) -> CalendarLegReading.Endpoint? {
        let tokens = title.split(separator: " ").map(String.init)
        let lower = tokens.map { $0.lowercased() }
        guard let toIndex = lower.firstIndex(where: { toWords.contains($0) && $0 != "→" }),
              toIndex >= 1, toIndex + 1 < tokens.count,
              lower[..<toIndex].contains(where: { isModeToken($0) }) else { return nil }
        let destination = endpoint(fromRouteText: tokens[(toIndex + 1)...].joined(separator: " "),
                                   isAirportCode: isAirportCode)
        return (destination?.isEmpty ?? true) ? nil : destination
    }

    private static func isModeToken(_ token: String) -> Bool {
        let word = token.trimmingCharacters(in: .punctuationCharacters)
        if flightWords.contains(word) || trainWords.contains(word) || ferryWords.contains(word)
            || busWords.contains(word) { return true }
        // A flight number ("IB3101", "3101").
        return PlannedTripChainer.containsDigit(word)
    }

    /// The place part at the end of a route's left side: "SK4417 Madrid" →
    /// "Madrid", "Flight: BA 117 London Heathrow" → "London Heathrow".
    private static func lastPlaceChunk(of text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        if let lastDigit = words.lastIndex(where: PlannedTripChainer.containsDigit) {
            words = Array(words[(lastDigit + 1)...])
        }
        while let first = words.first?.lowercased().replacingOccurrences(of: "\u{2019}", with: "'"),
              isModeToken(first) || first.hasSuffix(":")
                || ["from", "trip", "travel"].contains(first) || firstPersonWords.contains(first) {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    // MARK: - Endpoints

    /// An endpoint from one side of a route: a code in brackets or standing
    /// alone ("London (LHR)", "LHR", "Heathrow LHR"), plus the place text.
    static func endpoint(fromRouteText raw: String, isAirportCode: (String) -> Bool) -> CalendarLegReading.Endpoint? {
        let code = airportCodes(in: raw, isAirportCode: isAirportCode).first
        let text = PlannedTripChainer.cleanedPlace(raw)
        let place: String? = text.flatMap { value in
            // A side that is only the code carries no place text.
            if let code, value.uppercased() == code { return nil }
            return value
        }
        if place == nil && code == nil { return nil }
        return CalendarLegReading.Endpoint(text: place, airportCode: code)
    }

    /// A transport event's location: the departure as written, with its code
    /// when one is given ("Madrid MAD", "Heathrow Airport (LHR)").
    static func endpoint(fromLocation location: String, isAirportCode: (String) -> Bool) -> CalendarLegReading.Endpoint {
        CalendarLegReading.Endpoint(
            text: location,
            airportCode: airportCodes(in: location, isAirportCode: isAirportCode).first)
    }

    /// Three-capital tokens the table knows, in order. A lowercase or
    /// mixed-case word never counts ("Ath", "lhr" do not).
    static func airportCodes(in text: String, isAirportCode: (String) -> Bool) -> [String] {
        text.matches(of: Patterns.airportCode).compactMap { match in
            let code = String(match.1)
            return isAirportCode(code) ? code : nil
        }
    }

    /// Two known codes joined by a dash, slash, "to", an arrow or a space.
    static func airportCodePair(in text: String, isAirportCode: (String) -> Bool) -> (String, String)? {
        for match in text.matches(of: Patterns.airportCodePair) {
            let first = String(match.1), second = String(match.2)
            if first != second, isAirportCode(first), isAirportCode(second) { return (first, second) }
        }
        return nil
    }

    /// Whether a code pair alone makes a title a flight. Many short
    /// capitalised words are codes too ("FOR THE TEAM": Fortaleza, Teresina),
    /// so a pair separated by a space counts only when the title holds
    /// nothing else but flight numbers ("MAD OSL SK 4417"); a dash, slash,
    /// arrow or "to" between the codes is enough ("CDG → LHR • BA 246").
    static func codePairStandsAlone(_ pair: (String, String), in title: String) -> Bool {
        if title.contains(Patterns.joinedCodePair) { return true }
        var rest = title
        for code in [pair.0, pair.1] {
            if let range = rest.range(of: code) { rest.removeSubrange(range) }
        }
        rest = rest.replacing(Patterns.flightNumber, with: " ")
        return !rest.split(whereSeparator: { !$0.isLetter }).contains { $0.count > 1 }
    }

    // MARK: - Stays

    /// What to look up for a stay: its location, else the place its title
    /// names ("Trip to Cephalonia", "Wedding in Nafplio"), else, for an
    /// all-day or multi-day block, the title itself when it is only a place
    /// name ("Cephalonia"; the geocoder's offline city table decides).
    static func stayPlace(
        title: String, location: String?, snapshot: CalendarEventSnapshot
    ) -> (text: String, isBareTitle: Bool)? {
        if let location, !location.isEmpty { return (location, false) }
        if let destination = PlannedTripChainer.extractRoute(title: title).destination { return (destination, false) }
        if let destination = tripDestination(in: title) { return (destination, false) }
        let long = snapshot.isAllDay
            || snapshot.endDate.timeIntervalSince(snapshot.startDate) > PlannedTripDetector.multiDayThresholdSeconds
        guard long else { return nil }
        if let match = title.firstMatch(of: Patterns.inOrAtPlace),
           let place = PlannedTripChainer.cleanedPlace(String(match.1)) {
            return (place, false)
        }
        let bare = title.trimmingCharacters(in: CharacterSet.letters.union(.whitespaces).inverted)
        let words = bare.split(separator: " ")
        if (1...3).contains(words.count), words.allSatisfy({ $0.first?.isUppercase == true }) {
            return (bare, true)
        }
        return nil
    }

    /// Words for a place to sleep, in the languages above: a title holding
    /// one is a stay ("Hotel: Harbour Inn", "Check-in Casa Mirrow").
    private static let stayWords: Set<String> = [
        "hotel", "hotels", "hostel", "motel", "resort", "airbnb", "accommodation", "lodging", "guesthouse",
        "stay", "checkin", "checkout", "hôtel", "hébergement", "hebergement", "hostal", "alojamiento",
        "alojamento", "hospedagem", "pousada", "albergo", "unterkunft", "accommodatie", "boende", "nocleg",
        "otel", "oteli", "konaklama", "ξενοδοχείο", "ξενοδοχειο", "отель", "гостиница", "فندق",
        "ホテル", "旅館", "酒店", "宾馆", "民宿", "호텔", "숙소",
    ]

    /// Whether the title reads as a stay: a stay word, "check in" or
    /// "check out" (however hyphenated), or a Booking.com reservation.
    static func readsAsStay(_ title: String) -> Bool {
        let lower = title.lowercased()
        let words = wordTokens(lower)
        if words.contains(where: { stayWords.contains($0) }) { return true }
        for (word, next) in zip(words, words.dropFirst())
        where (word == "check" && (next == "in" || next == "out")) || (word == "booking" && next == "com") {
            return true
        }
        return stayWords.contains { $0.unicodeScalars.first.map(isCJKOrArabic) == true && lower.contains($0) }
    }

    /// Words for a trip or holiday, which a stay's title pairs with its
    /// place ("Reise nach Wien", "Viagem para Lisboa", "رحلة إلى دبي").
    private static let tripWords: Set<String> = [
        "trip", "travel", "journey", "holiday", "holidays", "vacation", "getaway", "reise", "urlaub",
        "viaje", "vacaciones", "viagem", "férias", "ferias", "voyage", "vacances", "séjour", "sejour",
        "viaggio", "vacanza", "vacanze", "ταξίδι", "ταξιδι", "διακοπές", "διακοπες", "رحلة", "عطلة",
        "gezi", "gezisi", "tatil", "tatili", "reis", "vakantie", "resa", "semester", "podróż", "wyjazd",
    ]
    /// Prepositions after a trip word that lead to its place.
    private static let tripPrepositions: Set<String> = [
        "to", "in", "nach", "a", "à", "au", "aux", "en", "para", "pra", "per", "naar", "στη", "στην", "στο",
        "στον", "για", "إلى", "الى", "في", "till", "do", "w",
    ]

    /// The place a trip title names in the languages above: a trip word, a
    /// preposition, then the place; or the place, then a suffix-style trip
    /// word ("東京旅行", "파리 여행", "Roma gezisi").
    static func tripDestination(in title: String) -> String? {
        let tokens = title.split(separator: " ").map(String.init)
        let lower = tokens.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        if let tripIndex = lower.firstIndex(where: { tripWords.contains($0) }),
           tripIndex + 2 < tokens.count + 0, tripPrepositions.contains(lower[tripIndex + 1]) {
            if let place = PlannedTripChainer.cleanedPlace(tokens[(tripIndex + 2)...].joined(separator: " ")) {
                return place
            }
        }
        if let match = title.firstMatch(of: Patterns.tripSuffix),
           let place = PlannedTripChainer.cleanedPlace(String(match.1)) {
            return place
        }
        return nil
    }

    private static func wordTokens(_ lower: String) -> [String] {
        lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// The reader's regexes, each built once. A `Regex` literal evaluated
    /// inside a function is rebuilt on every call (0.2 ms for one pattern),
    /// and the scan reads hundreds of events. `Regex` is not `Sendable` only
    /// because of its generic output; a stored one is immutable and is
    /// matched concurrently without locks.
    private enum Patterns {
        nonisolated(unsafe) static let leadingFlightNumber = /^\s*[A-Z][A-Z0-9]\s?[0-9]{1,4}\s+\p{L}/
        nonisolated(unsafe) static let fromTo = /(?i)\bfrom\s+(.+?)\s+(?:to|→)\s+(.+)$/
        nonisolated(unsafe) static let originToDestination = /(?i)^(.*?\S)\s+to\s+(.+)$/
        nonisolated(unsafe) static let modeToDestination = /(?i)^(?:\W*)(?:trip|flight|travel|drive|ferry|boat|train|bus|sail(?:ing)?|fly(?:ing)?)\s+to\s+(.+)$/
        nonisolated(unsafe) static let toDestination = /(?i)^(?:.*?\b)?to\s+(.+)$/
        nonisolated(unsafe) static let markedDestination = /(?:飞往|飛往|前往)\s*([^\s的]+)|([^\s]+?)\s*行き|([^\s]+?)행(?:\s|$)|(\S+(?:\s\S+)?)\s+uçuşu/
        nonisolated(unsafe) static let airportCode = /(?:^|[^A-Za-z0-9])([A-Z]{3})(?![A-Za-z0-9])/
        nonisolated(unsafe) static let airportCodePair = /(?:^|[^A-Za-z0-9])\(?([A-Z]{3})\)?\s*(?:-|\u{2013}|\u{2014}|\/|>|\u{2192}|\bto\b|\s)\s*\(?([A-Z]{3})\)?(?![A-Za-z0-9])/
        nonisolated(unsafe) static let joinedCodePair = /\b[A-Z]{3}\)?\s*(?:-|\u{2013}|\u{2014}|\/|>|\u{2192}|\bto\b)\s*\(?[A-Z]{3}\b/
        nonisolated(unsafe) static let flightNumber = /\b[A-Z0-9]{2}\s?[0-9]{1,4}\b/
        nonisolated(unsafe) static let inOrAtPlace = /\b(?:in|at)\s+(\p{Lu}[\p{L}'\- ]+)$/
        nonisolated(unsafe) static let tripSuffix = /^\s*(\S+(?:\s\S+)?)\s*(?:旅行|여행|之旅|\sgezisi|\statili)\s*$/
    }
}
