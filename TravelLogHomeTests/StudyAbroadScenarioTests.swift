//
//  StudyAbroadScenarioTests.swift
//  TravelLogTests
//
//  Characterization harness for a semester abroad. It builds one
//  synthetic but realistic live trace and drives it through the real lanes:
//  `PingRecorder.processLocations` → `StayClusterer` → the full
//  `TripClassifier` pipeline (Foundation Models pinned off), with the
//  home-change reconciliation and the home-area healing trigger wired the way
//  Settings and app launch wire them. Home seeds are the real urban centres
//  from the bundled geocoder. Every variant prints a table of what came out
//  and checks the observed output of the classification pipeline.
//
//  Run (the variants are opt-in; without the variable only `premises` runs):
//      TEST_RUNNER_STUDY_ABROAD_REPORT=/path/to/report.txt \
//      xcodebuild test -project TravelLog.xcodeproj -scheme TravelLog \
//        -destination 'platform=iOS Simulator,name=iPhone 17' \
//        -only-testing:TravelLogHomeTests/StudyAbroadScenarioTests \
//        -parallel-testing-enabled NO
//  The tables always go to the test log; the file is appended to when the
//  variable names one (xcodebuild strips the TEST_RUNNER_ prefix, and the
//  variable does not arrive with parallel testing on). The first variant
//  test starts every variant at once, each on its own store: about seven
//  minutes of wall time for all fifteen, against about a minute for one alone.
//  Add TEST_RUNNER_STUDY_ABROAD_SERIAL=1 to start each variant only when its
//  own test asks for it (the way to run a single test).
//
//  Cadence: two pipeline passes a day (12:00 and 21:30 UTC), the launch
//  healing check once a day after the evening pass.
//
//  What the harness mirrors by hand, because the production entry point reads
//  the wall clock or the app singletons:
//  - Settings "Add Home, Keep Both": a `Home` row with `startedAt` = the
//    scenario's now, then `applyHomeChangeCore` behind a shape and orbit
//    prime, then a full pipeline pass when stays were reset, then the healing
//    trigger. This is `TripClassifier.applyHomeChange` without its title
//    stage (Foundation Models).
//  - Settings "end a Home": `endedAt` = the scenario's now, nothing else.
//  - Launch healing: `HomeAreaHealing.healIfNeeded` with stages bound to this
//    store; its title stage is empty.
//  Scenario dates are in 2027 and 2028, which is the future for the wall
//  clock, so the code paths that compare stays with `Date.now` behave as in a
//  replay, not as live: the 15-minute provisional fast path never opens, an
//  OPEN trip's summary is built without the home-place filter, and
//  `provisionalOpenDue` sees every stay as fresh, so the pipeline's back half
//  runs on every pass instead of only when something changed.
//

import CoreLocation
import EventKit
import Foundation
import Testing
@testable import TravelLog

// MARK: - Scenario clock

/// Day 0 is Monday 2027-08-09, the flight from Bucharest to Toulouse.
enum SAClock {
    static let bucharest = TimeZone(identifier: "Europe/Bucharest")!
    static let toulouse = TimeZone(identifier: "Europe/Paris")!
    static let utc = TimeZone(secondsFromGMT: 0)!

    static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// Local wall time `hour` (may exceed 24) on scenario day `day` in `zone`.
    static func at(_ day: Int, _ hour: Double, _ zone: TimeZone) -> Date {
        let calendar = calendar(zone)
        let base = calendar.date(from: DateComponents(year: 2027, month: 8, day: 9))!
        let carry = Int((hour / 24).rounded(.down))
        let local = hour - Double(carry) * 24
        let dayStart = calendar.date(byAdding: .day, value: day + carry, to: base)!
        var components = calendar.dateComponents([.year, .month, .day], from: dayStart)
        let seconds = Int((local * 3600).rounded())
        components.hour = seconds / 3600
        components.minute = (seconds % 3600) / 60
        components.second = seconds % 60
        return calendar.date(from: components)!
    }

    static func absolute(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0,
                         _ zone: TimeZone) -> Date {
        let instant = calendar(zone).date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute))!
        return calendar(zone).date(byAdding: .day, value: -35, to: instant)!
    }

    /// Scenario day as a decimal, measured in UTC from day 0 00:00 UTC.
    static func dayNumber(_ date: Date) -> Double {
        date.timeIntervalSince(at(0, 0, utc)) / 86_400
    }

    static func stamp(_ date: Date?) -> String {
        guard let date else { return "none" }
        let formatter = DateFormatter()
        formatter.calendar = calendar(utc)
        formatter.timeZone = utc
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm'Z'"
        return formatter.string(from: date) + String(format: " (d%.1f)", dayNumber(date))
    }
}

// MARK: - Deterministic randomness

struct SARandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    static func forDay(_ day: Int, salt: UInt64) -> SARandom {
        SARandom(seed: salt ^ (UInt64(bitPattern: Int64(day)) &* 0x9E37_79B9_7F4A_7C15))
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func range(_ low: Double, _ high: Double) -> Double { low + (high - low) * unit() }
    mutating func chance(_ probability: Double) -> Bool { unit() < probability }
}

// MARK: - Places

struct SAPlace: Sendable {
    let name: String
    let lat: Double
    let lon: Double

    init(_ name: String, _ lat: Double, _ lon: Double) {
        self.name = name
        self.lat = lat
        self.lon = lon
    }
}

enum SAPlaces {
    // Bucharest, ordinary life.
    static let bucHome = SAPlace("Bucharest home", 44.45, 26.10)
    static let bucUni = SAPlace("Bucharest university", 44.47, 26.05)
    static let bucGym = SAPlace("Bucharest gym", 44.42, 26.01)
    static let bucNorth = SAPlace("Bucharest north", 44.50, 26.21)
    static let bucSouth = SAPlace("Bucharest south", 44.37, 26.12)
    static let bucAirport = SAPlace("Bucharest airport", 44.57, 26.08)
    // Toulouse, ordinary life.
    static let tlsFlat = SAPlace("Toulouse flat", 43.60, 1.41)
    static let tlsCampus = SAPlace("Toulouse campus", 43.56, 1.40)
    static let tlsLunch = SAPlace("Toulouse cafe", 43.58, 1.48)
    static let tlsNorth = SAPlace("Toulouse outing", 43.62, 1.41)
    static let tlsWest = SAPlace("Toulouse west", 43.59, 1.39)
    static let tlsEast = SAPlace("Toulouse east", 43.63, 1.41)
    static let tlsAirport = SAPlace("Toulouse airport", 43.63, 1.37)
    static let tlsHotel = SAPlace("Toulouse hotel", 43.60, 1.40)
    static let tlsAttraction = SAPlace("Toulouse tower", 43.65, 1.40)
    // Excursions.
    static let cahors = SAPlace("Cahors", 44.45, 1.44)
    static let cahorsLineStation = SAPlace("Cahors line station", 44.29, 1.49)
    static let fontanes = SAPlace("Fontanes", 44.31, 1.50)
    static let encamp = SAPlace("Encamp", 42.55, 1.62)
    static let encampOutskirts = SAPlace("Encamp outskirts", 42.53, 1.58)
    static let foix = SAPlace("Foix station", 42.97, 1.61)
    static let montpellier = SAPlace("Montpellier", 43.61, 3.88)
    static let montpellierNorth = SAPlace("Montpellier north", 43.63, 3.86)
    static let pezenas = SAPlace("Pézenas", 43.46, 3.42)
    static let montpellierAirport = SAPlace("Montpellier airport", 43.58, 3.96)
    static let villefranche = SAPlace("Villefranche-de-Lauragais station", 43.40, 1.72)
    static let castelnaudary = SAPlace("Castelnaudary station", 43.32, 1.95)
    static let isleJourdain = SAPlace("L'Isle-Jourdain", 43.61, 1.08)

    static let bucharestLife = [bucHome, bucUni, bucGym, bucNorth, bucSouth]
    static let toulouseLife = [tlsFlat, tlsCampus, tlsLunch, tlsNorth, tlsWest, tlsEast,
                               tlsHotel, tlsAttraction]
    static let probes = bucharestLife + [bucAirport] + toulouseLife
        + [tlsAirport, isleJourdain, fontanes, cahors, encamp, montpellier, montpellierAirport]
}

// MARK: - Trace

struct SAFix: Sendable {
    let time: Date
    let lat: Double
    let lon: Double
}

/// S1 "Semester": four weeks of Bucharest life, fly out on day 0, 150 days in
/// Toulouse (Cahors day 18, Encamp days 39 to 41, Bucharest weekend days 60 to
/// 63, Montpellier days 100 to 105), fly back on day 150, Bucharest life, a
/// four-day Toulouse holiday on days 232 to 236, one more Bucharest week.
struct SATrace {
    struct DayTrip: Sendable {
        let day: Int
        let place: SAPlace
        let dwellHours: Double
        /// One fix halfway out, 6 to 21 minutes before arriving: a single-fix
        /// stay inside the excursion with a few minutes of dwell.
        let fixOnTheWay: Bool
        /// One fix halfway on BOTH legs, each 36 minutes before the next fix
        /// (sparse significant-change delivery). The clusterer's midpoint
        /// extension gives each of the two single-fix stays about 18 minutes.
        var sparseWaypoints = false
    }

    struct Options: Sendable {
        /// V5: the Bucharest weekend leaves one live ping at home and nothing else.
        var sparseHomeWeekend = false
        /// V8: no fix on the flight day and none for 48 hours after landing.
        var silentArrival = false
        /// V7: same-day returns from one nearby place.
        var dayTrips: [DayTrip] = []
    }

    static let firstDay = -28
    static let lastDay = 243
    /// Candidate day-trip days. Reserved in every variant so the silent-day
    /// draw is identical whether or not a variant uses them.
    static let dayTripDays = [25, 53, 81, 123]

    private static let planSalt: UInt64 = 0x5A_E2A5_0001
    private static let silentSalt: UInt64 = 0x5A_E2A5_0002
    private static let silentProbability = 0.07

    private var fixes: [SAFix] = []
    private let options: Options

    static func build(_ options: Options) -> [SAFix] {
        var trace = SATrace(options: options)
        for day in firstDay...lastDay { trace.emit(day) }
        return trace.fixes.sorted { $0.time < $1.time }
    }

    private init(options: Options) { self.options = options }

    private static let protectedDays: Set<Int> = {
        var days = Set<Int>()
        func protect(_ range: ClosedRange<Int>) { days.formUnion(range) }
        protect(firstDay...(firstDay + 1))
        protect(-1...2)
        protect(17...19)
        protect(38...42)
        protect(44...46)
        protect(59...64)
        protect(99...106)
        protect(149...151)
        protect(231...237)
        protect((lastDay - 1)...lastDay)
        for day in dayTripDays { protect((day - 1)...(day + 1)) }
        return days
    }()

    /// A day with no fix at all: the phone stayed put or tracking lapsed.
    static func isSilent(_ day: Int) -> Bool {
        guard !protectedDays.contains(day) else { return false }
        var random = SARandom.forDay(day, salt: silentSalt)
        return random.chance(silentProbability)
    }

    // MARK: Emission primitives

    /// The last place a `dwell` left, so the next one can add a fix on the way.
    private var lastDwell: (place: SAPlace, day: Int, leave: Double, zone: TimeZone)?

    private mutating func emitFix(_ place: SAPlace, _ day: Int, _ hour: Double, _ zone: TimeZone,
                                  _ random: inout SARandom, spread: Double) {
        fixes.append(SAFix(
            time: SAClock.at(day, hour, zone),
            lat: place.lat + random.range(-spread, spread),
            lon: place.lon + random.range(-spread, spread) * 1.5))
    }

    /// One isolated fix, as when passing through a station.
    private mutating func ping(_ place: SAPlace, _ day: Int, _ hour: Double, _ zone: TimeZone,
                               _ random: inout SARandom, spread: Double = 0.0012) {
        emitFix(place, day, hour, zone, &random, spread: spread)
        lastDwell = nil
    }

    /// Fixes for being at `place` from `from` to `to` local hours: one on
    /// arrival, usually a second within half an hour, then every 40 to 90
    /// minutes, and usually one just before leaving. A move of 6.5 km or more
    /// from the previous place the same day usually leaves one fix on the way,
    /// 6 to 21 minutes before arriving, which clusters into a single-fix stay
    /// of its own with a few minutes of dwell.
    private mutating func dwell(_ place: SAPlace, _ day: Int, _ from: Double, _ to: Double,
                                _ zone: TimeZone, _ random: inout SARandom,
                                spread: Double = 0.0012) {
        if let previous = lastDwell, previous.day == day, previous.zone == zone,
           (0.25...2.0).contains(from - previous.leave),
           HomeOrbit.greatCircleKm(previous.place.lat, previous.place.lon,
                                   place.lat, place.lon) >= 6.5,
           random.chance(0.85) {
            let midway = SAPlace("on the way",
                                 (previous.place.lat + place.lat) / 2,
                                 (previous.place.lon + place.lon) / 2)
            emitFix(midway, day, from - random.range(0.1, 0.35), zone, &random, spread: 0.002)
        }
        var last = from + random.range(0, 0.05)
        emitFix(place, day, last, zone, &random, spread: spread)
        if to - from >= 0.4, random.chance(0.85) {
            last = from + random.range(0.22, 0.45)
            emitFix(place, day, last, zone, &random, spread: spread)
        }
        while true {
            let next = last + random.range(0.7, 1.5)
            guard next < to - 0.25 else { break }
            last = next
            emitFix(place, day, last, zone, &random, spread: spread)
        }
        let leaving = to - random.range(0.03, 0.12)
        if leaving - last > 0.2, random.chance(0.8) {
            emitFix(place, day, leaving, zone, &random, spread: spread)
        }
        lastDwell = (place, day, to, zone)
    }

    // MARK: Day plans

    private mutating func emit(_ day: Int) {
        var random = SARandom.forDay(day, salt: Self.planSalt)
        let bucharest = SAClock.bucharest
        let toulouse = SAClock.toulouse
        let p = SAPlaces.self

        if let trip = options.dayTrips.first(where: { $0.day == day }) {
            dayTrip(trip, &random)
            return
        }
        if options.silentArrival, (0...2).contains(day) {
            // Landed about 12:35 on day 0; the first fix comes 48 hours later.
            if day == 2 {
                dwell(p.tlsFlat, day, 12.7, 16.8, toulouse, &random)
                dwell(p.tlsFlat, day, 18.5, 22.4, toulouse, &random)
            }
            return
        }
        if options.sparseHomeWeekend, (60...63).contains(day) {
            switch day {
            case 60:
                dwell(p.tlsFlat, day, 7.8, 8.3, toulouse, &random)
                dwell(p.tlsCampus, day, 9.0, 12.5, toulouse, &random)
                dwell(p.tlsFlat, day, 13.0, 14.5, toulouse, &random)
            case 61:
                ping(p.bucHome, day, 15.0, bucharest, &random)
            case 63:
                dwell(p.tlsFlat, day, 15.7, 18.2, toulouse, &random)
                dwell(p.tlsFlat, day, 20.0, 22.4, toulouse, &random)
            default:
                break
            }
            return
        }

        switch day {
        case 0:
            dwell(p.bucHome, day, 6.7, 7.2, bucharest, &random)
            dwell(p.bucAirport, day, 8.2, 9.4, bucharest, &random, spread: 0.003)
            dwell(p.tlsAirport, day, 12.7, 13.2, toulouse, &random, spread: 0.003)
            dwell(p.tlsFlat, day, 14.2, 17.2, toulouse, &random)
            dwell(p.tlsFlat, day, 18.5, 22.6, toulouse, &random)
        case 18:
            dwell(p.tlsFlat, day, 7.5, 7.95, toulouse, &random)
            ping(p.cahorsLineStation, day, 8.85, toulouse, &random)
            dwell(p.cahors, day, 9.6, 17.9, toulouse, &random, spread: 0.005)
            ping(p.cahorsLineStation, day, 18.7, toulouse, &random)
            dwell(p.tlsFlat, day, 19.75, 22.2, toulouse, &random)
        case 39:
            dwell(p.tlsFlat, day, 7.8, 8.3, toulouse, &random)
            dwell(p.tlsCampus, day, 9.0, 12.5, toulouse, &random)
            dwell(p.tlsFlat, day, 13.1, 14.0, toulouse, &random)
            ping(p.foix, day, 15.6, toulouse, &random)
            dwell(p.encamp, day, 16.5, 22.6, toulouse, &random, spread: 0.004)
        case 40:
            dwell(p.encamp, day, 9.5, 12.5, toulouse, &random, spread: 0.004)
            dwell(p.encampOutskirts, day, 13.3, 15.3, toulouse, &random)
            dwell(p.encamp, day, 16.0, 22.5, toulouse, &random, spread: 0.004)
        case 41:
            dwell(p.encamp, day, 9.0, 14.8, toulouse, &random, spread: 0.004)
            ping(p.foix, day, 15.8, toulouse, &random)
            dwell(p.tlsFlat, day, 17.4, 22.2, toulouse, &random)
        case 60:
            dwell(p.tlsFlat, day, 7.8, 8.3, toulouse, &random)
            dwell(p.tlsCampus, day, 9.0, 12.5, toulouse, &random)
            dwell(p.tlsFlat, day, 13.0, 14.5, toulouse, &random)
            dwell(p.tlsAirport, day, 15.5, 16.2, toulouse, &random, spread: 0.003)
            dwell(p.bucAirport, day, 21.25, 21.8, bucharest, &random, spread: 0.003)
            dwell(p.bucHome, day, 22.5, 23.8, bucharest, &random)
        case 61:
            dwell(p.bucHome, day, 10.5, 11.5, bucharest, &random)
            dwell(p.bucNorth, day, 12.5, 16.0, bucharest, &random)
            dwell(p.bucHome, day, 17.0, 19.0, bucharest, &random)
            dwell(p.bucHome, day, 21.0, 23.2, bucharest, &random)
        case 62:
            dwell(p.bucHome, day, 11.0, 12.0, bucharest, &random)
            dwell(p.bucSouth, day, 13.0, 15.5, bucharest, &random)
            dwell(p.bucHome, day, 16.5, 18.5, bucharest, &random)
            dwell(p.bucHome, day, 20.5, 22.9, bucharest, &random)
        case 63:
            dwell(p.bucHome, day, 8.0, 8.6, bucharest, &random)
            dwell(p.bucAirport, day, 10.0, 11.3, bucharest, &random, spread: 0.003)
            dwell(p.tlsAirport, day, 14.2, 14.7, toulouse, &random, spread: 0.003)
            dwell(p.tlsFlat, day, 15.7, 18.2, toulouse, &random)
            dwell(p.tlsFlat, day, 20.0, 22.4, toulouse, &random)
        case 100:
            dwell(p.tlsFlat, day, 8.0, 8.5, toulouse, &random)
            ping(p.villefranche, day, 9.7, toulouse, &random)
            ping(p.castelnaudary, day, 10.85, toulouse, &random)
            ping(p.montpellierAirport, day, 11.6, toulouse, &random)
            dwell(p.montpellier, day, 12.2, 22.8, toulouse, &random, spread: 0.006)
        case 101:
            dwell(p.montpellier, day, 9.5, 13.0, toulouse, &random, spread: 0.006)
            dwell(p.montpellierNorth, day, 13.6, 16.5, toulouse, &random)
            dwell(p.montpellier, day, 17.2, 23.0, toulouse, &random, spread: 0.006)
        case 102:
            dwell(p.montpellier, day, 9.0, 9.8, toulouse, &random, spread: 0.006)
            dwell(p.pezenas, day, 10.6, 16.0, toulouse, &random, spread: 0.004)
            dwell(p.montpellier, day, 17.0, 22.5, toulouse, &random, spread: 0.006)
        case 103:
            dwell(p.montpellier, day, 10.0, 22.9, toulouse, &random, spread: 0.008)
        case 104:
            dwell(p.montpellier, day, 10.5, 14.0, toulouse, &random, spread: 0.006)
            dwell(p.montpellierNorth, day, 14.7, 18.0, toulouse, &random)
            dwell(p.montpellier, day, 18.8, 23.3, toulouse, &random, spread: 0.006)
        case 105:
            dwell(p.montpellier, day, 9.0, 12.8, toulouse, &random, spread: 0.006)
            ping(p.montpellierAirport, day, 13.6, toulouse, &random)
            ping(p.castelnaudary, day, 14.5, toulouse, &random)
            ping(p.villefranche, day, 15.7, toulouse, &random)
            dwell(p.tlsFlat, day, 17.0, 22.2, toulouse, &random)
        case 150:
            dwell(p.tlsFlat, day, 7.5, 8.1, toulouse, &random)
            dwell(p.tlsAirport, day, 9.5, 10.8, toulouse, &random, spread: 0.003)
            dwell(p.bucAirport, day, 15.5, 16.0, bucharest, &random, spread: 0.003)
            dwell(p.bucHome, day, 17.0, 21.7, bucharest, &random)
        case 232:
            dwell(p.bucHome, day, 6.5, 7.0, bucharest, &random)
            dwell(p.bucAirport, day, 8.0, 9.3, bucharest, &random, spread: 0.003)
            dwell(p.tlsAirport, day, 12.6, 13.1, toulouse, &random, spread: 0.003)
            dwell(p.tlsHotel, day, 14.2, 22.6, toulouse, &random, spread: 0.005)
        case 233:
            dwell(p.tlsHotel, day, 9.0, 10.0, toulouse, &random)
            dwell(p.tlsAttraction, day, 10.8, 13.2, toulouse, &random)
            dwell(p.tlsHotel, day, 14.0, 23.0, toulouse, &random, spread: 0.005)
        case 234:
            dwell(p.tlsHotel, day, 9.5, 10.2, toulouse, &random)
            dwell(p.tlsEast, day, 11.0, 14.0, toulouse, &random)
            dwell(p.tlsHotel, day, 15.0, 23.0, toulouse, &random, spread: 0.005)
        case 235:
            dwell(p.tlsHotel, day, 10.0, 12.5, toulouse, &random, spread: 0.005)
            dwell(p.tlsCampus, day, 13.2, 16.0, toulouse, &random)
            dwell(p.tlsHotel, day, 17.0, 23.0, toulouse, &random, spread: 0.005)
        case 236:
            dwell(p.tlsHotel, day, 8.5, 9.1, toulouse, &random)
            dwell(p.tlsAirport, day, 10.8, 12.1, toulouse, &random, spread: 0.003)
            dwell(p.bucAirport, day, 16.7, 17.2, bucharest, &random, spread: 0.003)
            dwell(p.bucHome, day, 18.2, 22.2, bucharest, &random)
        case 1...149:
            guard !Self.isSilent(day) else { return }
            toulouseDay(day, &random)
        default:
            guard !Self.isSilent(day) else { return }
            bucharestDay(day, &random)
        }
    }

    private static func isWeekend(_ day: Int) -> Bool {
        ((day % 7) + 7) % 7 >= 5
    }

    private mutating func toulouseDay(_ day: Int, _ random: inout SARandom) {
        let zone = SAClock.toulouse
        let p = SAPlaces.self
        if !Self.isWeekend(day) {
            dwell(p.tlsFlat, day, 7.8, 8.3, zone, &random)
            dwell(p.tlsCampus, day, 9.0, 12.8, zone, &random)
            if random.chance(0.7) { dwell(p.tlsLunch, day, 13.05, 13.8, zone, &random) }
            if random.chance(0.85) { dwell(p.tlsCampus, day, 14.05, 17.0, zone, &random) }
            dwell(p.tlsFlat, day, 17.7, 19.8, zone, &random)
            if random.chance(0.45) {
                let out = [p.tlsNorth, p.tlsEast, p.tlsWest][Int(random.next() % 3)]
                dwell(out, day, 20.3, 22.6, zone, &random)
                dwell(p.tlsFlat, day, 23.1, 23.5, zone, &random)
            } else if random.chance(0.3) {
                // A quick errand across town: one fix there, then home again.
                let errand = [p.tlsNorth, p.tlsEast, p.tlsWest][Int(random.next() % 3)]
                ping(errand, day, 20.6, zone, &random)
                ping(p.tlsFlat, day, 21.5, zone, &random)
                if random.chance(0.5) { ping(p.tlsFlat, day, 23.0, zone, &random) }
            } else {
                if random.chance(0.6) { ping(p.tlsFlat, day, 21.5, zone, &random) }
                if random.chance(0.5) { ping(p.tlsFlat, day, 23.0, zone, &random) }
            }
            return
        }
        switch random.next() % 3 {
        case 0:
            dwell(p.tlsFlat, day, 10.5, 11.2, zone, &random)
            dwell(p.tlsWest, day, 11.8, 13.1, zone, &random)
            dwell(p.tlsFlat, day, 13.7, 17.0, zone, &random)
            dwell(p.tlsEast, day, 17.7, 19.5, zone, &random)
            dwell(p.tlsFlat, day, 20.2, 22.2, zone, &random)
        case 1:
            dwell(p.tlsFlat, day, 11.0, 12.0, zone, &random)
            dwell(p.tlsNorth, day, 12.7, 15.5, zone, &random)
            dwell(p.tlsFlat, day, 16.2, 18.0, zone, &random)
            if random.chance(0.7) { ping(p.tlsFlat, day, 20.0, zone, &random) }
            if random.chance(0.6) { ping(p.tlsFlat, day, 22.5, zone, &random) }
        default:
            dwell(p.tlsFlat, day, 9.5, 10.0, zone, &random)
            dwell(p.tlsCampus, day, 10.6, 16.0, zone, &random)
            dwell(p.tlsFlat, day, 16.7, 19.0, zone, &random)
            dwell(p.tlsEast, day, 20.0, 23.5, zone, &random)
            dwell(p.tlsFlat, day, 24.2, 24.5, zone, &random)
        }
    }

    private mutating func bucharestDay(_ day: Int, _ random: inout SARandom) {
        let zone = SAClock.bucharest
        let p = SAPlaces.self
        if !Self.isWeekend(day) {
            dwell(p.bucHome, day, 7.9, 8.4, zone, &random)
            dwell(p.bucUni, day, 9.1, 13.0, zone, &random)
            if random.chance(0.5) { dwell(p.bucGym, day, 13.6, 15.0, zone, &random) }
            if random.chance(0.6) { dwell(p.bucUni, day, 15.6, 17.5, zone, &random) }
            dwell(p.bucHome, day, 18.2, 20.0, zone, &random)
            if random.chance(0.4) {
                dwell(p.bucNorth, day, 20.8, 23.3, zone, &random)
                dwell(p.bucHome, day, 24.0, 24.4, zone, &random)
            } else if random.chance(0.3) {
                let errand = [p.bucGym, p.bucSouth, p.bucUni][Int(random.next() % 3)]
                ping(errand, day, 20.8, zone, &random)
                ping(p.bucHome, day, 21.7, zone, &random)
                if random.chance(0.5) { ping(p.bucHome, day, 23.2, zone, &random) }
            } else {
                if random.chance(0.6) { ping(p.bucHome, day, 21.7, zone, &random) }
                if random.chance(0.5) { ping(p.bucHome, day, 23.2, zone, &random) }
            }
            return
        }
        dwell(p.bucHome, day, 10.5, 11.5, zone, &random)
        if random.chance(0.5) {
            dwell(p.bucSouth, day, 12.3, 15.0, zone, &random)
        } else {
            dwell(p.bucNorth, day, 12.5, 16.0, zone, &random)
        }
        dwell(p.bucHome, day, 16.8, 18.2, zone, &random)
        if random.chance(0.5) { dwell(p.bucGym, day, 18.8, 20.5, zone, &random) }
        dwell(p.bucHome, day, 21.2, 23.0, zone, &random)
    }

    /// Flat, out to the place for `dwellHours`, back to the flat the same day.
    /// The fix on the way is explicit here, never drawn, so a variant controls
    /// exactly which excursions hold a stay outside the place itself.
    private mutating func dayTrip(_ trip: DayTrip, _ random: inout SARandom) {
        let zone = SAClock.toulouse
        let p = SAPlaces.self
        let day = trip.day
        dwell(p.tlsFlat, day, 8.0, 8.5, zone, &random)
        let arrive = 9.5
        let leave = arrive + trip.dwellHours
        let midway = SAPlace("on the way", (p.tlsFlat.lat + trip.place.lat) / 2,
                             (p.tlsFlat.lon + trip.place.lon) / 2)
        if trip.sparseWaypoints {
            ping(midway, day, arrive - 0.6, zone, &random, spread: 0.002)
        } else if trip.fixOnTheWay {
            ping(midway, day, arrive - random.range(0.1, 0.35), zone, &random, spread: 0.002)
        }
        lastDwell = nil
        dwell(trip.place, day, arrive, leave, zone, &random, spread: 0.003)
        let back = leave + 1.0
        if trip.sparseWaypoints {
            ping(midway, day, back - 0.6, zone, &random, spread: 0.002)
        }
        lastDwell = nil
        dwell(p.tlsFlat, day, back, back + 0.7, zone, &random)
        if back < 13.0 { dwell(p.tlsCampus, day, 14.0, 17.0, zone, &random) }
        dwell(p.tlsFlat, day, 17.7, 19.8, zone, &random)
        ping(p.tlsFlat, day, 21.5, zone, &random)
        ping(p.tlsFlat, day, 23.0, zone, &random)
    }

    // MARK: Imported pre-history (V4)

    /// A four-day Toulouse holiday in March 2026, with Bucharest photos before
    /// and after it. Every date precedes the Bucharest Home row.
    static func importedHoliday() -> [ImportedPingCandidate] {
        let bucharest = SAClock.bucharest
        let toulouse = SAClock.toulouse
        let p = SAPlaces.self
        var random = SARandom(seed: 0x5A_E2A5_0003)
        var out: [ImportedPingCandidate] = []
        func photo(_ place: SAPlace, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int,
                   _ zone: TimeZone, year: Int = 2026) {
            out.append(ImportedPingCandidate(
                timestamp: SAClock.absolute(year, month, day, hour, minute, zone),
                latitude: place.lat + random.range(-0.002, 0.002),
                longitude: place.lon + random.range(-0.003, 0.003),
                horizontalAccuracy: 10))
        }
        photo(p.bucHome, 3, 28, 13, 0, bucharest)
        photo(p.bucHome, 4, 5, 12, 0, bucharest)
        photo(p.bucHome, 4, 5, 12, 20, bucharest)
        photo(p.tlsHotel, 4, 10, 14, 0, toulouse)
        photo(p.tlsHotel, 4, 10, 16, 30, toulouse)
        photo(p.tlsHotel, 4, 10, 20, 0, toulouse)
        photo(p.tlsAttraction, 4, 11, 10, 0, toulouse)
        photo(p.tlsAttraction, 4, 11, 11, 15, toulouse)
        photo(p.tlsHotel, 4, 11, 13, 30, toulouse)
        photo(p.tlsHotel, 4, 11, 18, 0, toulouse)
        photo(p.tlsHotel, 4, 11, 21, 0, toulouse)
        photo(p.tlsLunch, 4, 12, 11, 0, toulouse)
        photo(p.tlsHotel, 4, 12, 15, 0, toulouse)
        photo(p.tlsHotel, 4, 12, 19, 30, toulouse)
        photo(p.tlsHotel, 4, 13, 10, 0, toulouse)
        photo(p.tlsHotel, 4, 13, 12, 30, toulouse)
        photo(p.bucHome, 4, 16, 13, 0, bucharest)
        photo(p.bucHome, 4, 16, 13, 30, bucharest)
        photo(p.bucHome, 7, 1, 19, 0, bucharest)
        photo(p.bucHome, 12, 25, 14, 0, bucharest)
        photo(p.bucHome, 5, 10, 18, 0, bucharest, year: 2027)
        return out.sorted { $0.timestamp < $1.timestamp }
    }
}

// MARK: - Harness

struct SAError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Collects the recovery records healing parks, from the classifier's sink
/// (off the main actor) and from the healing trigger's drain.
final class SAParkedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [DissolvedTripRecord] = []

    func append(_ incoming: [DissolvedTripRecord]) {
        lock.lock()
        defer { lock.unlock() }
        for record in incoming where !records.contains(where: { $0.id == record.id }) {
            records.append(record)
        }
    }

    var all: [DissolvedTripRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

struct SATripRow: Sendable, Equatable {
    let startDay: Double
    let endDay: Double?
    let isComplete: Bool
    let summary: String
    let countries: String
    let stays: Int
    let userEdited: Bool
    let customName: String?

    /// "d0→d60" or "d0→open": whole scenario days, UTC.
    var span: String {
        let end = endDay.map { "d\(Int($0.rounded(.down)))" } ?? "open"
        return "d\(Int(startDay.rounded(.down)))→\(end)"
    }
}

/// One printed table and the facts the pins read from it.
struct SASnapshot: Sendable {
    let title: String
    let text: String
    let trips: [SATripRow]
    let homeStartDays: [String: Double]
    let homeStaysByHome: [String: Int]
    let triplessDestinations: Int
    let suppressedGroups: Int
    let learnedDiscs: Int
    let dissolvedTrips: Int
    let travelDays: [Int: Int]

    var spans: [String] { trips.map(\.span) }
}

@MainActor
final class SAHarness {
    let container: ModelContainer
    let recorder: PingRecorder
    let clusterer: StayClusterer
    let classifier: TripClassifier
    let gate = PipelineGate(forTesting: ())
    let bucharestShape: HomeShape
    let toulouseShape: HomeShape

    private let healSuite: String
    private let healDefaults: UserDefaults
    let parked = SAParkedBox()
    let fixes: [SAFix]
    private var cursor = 0
    private var ticks: [(time: Date, heals: Bool)] = []
    private var tickIndex = 0
    private(set) var now: Date
    private(set) var notes: [String] = []
    private var notesShown = 0
    private(set) var passCount = 0
    private(set) var healChecks = 0
    private(set) var healRuns = 0
    private(set) var healMoved = 0
    private(set) var snapshots: [SASnapshot] = []

    static let installDate = SAClock.at(SATrace.firstDay, 0, SAClock.bucharest)
    static let traceEnd = SAClock.at(SATrace.lastDay + 1, 12, SAClock.utc)

    static func make(_ options: SATrace.Options = .init()) async throws -> SAHarness {
        let p = SAPlaces.self
        let bucharest = await HomeShapeProvider.shared.shape(
            latitude: p.bucHome.lat, longitude: p.bucHome.lon)
        let toulouse = await HomeShapeProvider.shared.shape(
            latitude: p.tlsFlat.lat, longitude: p.tlsFlat.lon)
        let harness = try SAHarness(options: options, bucharestShape: bucharest, toulouseShape: toulouse)
        await harness.classifier.setDissolvedRecordSink { [parked = harness.parked] records in
            parked.append(records)
        }
        // Onboarding: the Bucharest Home exists before any live fix.
        try await harness.insertHome(label: "Bucharest", place: p.bucHome, startedAt: installDate)
        return harness
    }

    private init(options: SATrace.Options, bucharestShape: HomeShape, toulouseShape: HomeShape) throws {
        container = try TestSupport.makeInMemoryContainer()
        recorder = PingRecorder(modelContainer: container)
        clusterer = StayClusterer(modelContainer: container)
        classifier = TripClassifier(modelContainer: container)
        self.bucharestShape = bucharestShape
        self.toulouseShape = toulouseShape
        healSuite = "StudyAbroadScenario-\(UUID().uuidString)"
        healDefaults = UserDefaults(suiteName: healSuite)!
        fixes = SATrace.build(options)
        now = Self.installDate
        // Two pipeline passes a day, at 12:00 and 21:30 UTC; the evening one
        // is followed by the launch healing check.
        for day in SATrace.firstDay...(SATrace.lastDay + 1) {
            ticks.append((SAClock.at(day, 12, SAClock.utc), false))
            ticks.append((SAClock.at(day, 21.5, SAClock.utc), true))
        }
    }

    func tearDown() {
        healDefaults.removePersistentDomain(forName: healSuite)
    }

    func note(_ text: String) {
        notes.append("\(SAClock.stamp(now))  \(text)")
    }

    // MARK: Ingest and passes

    private func ingest(upTo time: Date) async {
        var batch: [LiveLocationCandidate] = []
        while cursor < fixes.count, fixes[cursor].time <= time {
            let fix = fixes[cursor]
            batch.append(LiveLocationCandidate(CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: fix.lat, longitude: fix.lon),
                altitude: 0, horizontalAccuracy: 65, verticalAccuracy: -1,
                course: -1, speed: -1, timestamp: fix.time), source: .liveSLC))
            cursor += 1
        }
        guard !batch.isEmpty else { return }
        _ = await recorder.processLocations(batch, defaults: TestSupport.liveFloorFreeDefaults)
    }

    /// One app wake: cluster what arrived, then the ordinary pipeline pass.
    func pass(at time: Date, heals: Bool = false) async {
        now = max(now, time)
        await ingest(upTo: time)
        _ = await clusterer.clusterUnprocessedPings()
        _ = await classifier.classifyAndAssembleTripsWithGates(gate: gate)
        passCount += 1
        if heals { await heal() }
    }

    /// The launch healing check (`HomeAreaHealing.healIfNeeded`) on this store.
    func heal() async {
        healChecks += 1
        let classifier = self.classifier
        let gate = self.gate
        let stages = HomeAreaHealing.Stages(
            rescue: {},
            fingerprint: { await classifier.homeAreaFingerprint() },
            heal: { [weak self] stale in
                let outcome = await gate.runReturning(touching: [.stay, .trip]) {
                    await classifier.healHomeAreaCorrections(
                        pinnedTripIDs: [], staleCoverage: stale)
                }
                self?.healRuns += 1
                self?.healMoved += outcome.moved
                if outcome.moved > 0 || outcome.failed {
                    self?.note("healing ran and moved \(outcome.moved) trip(s) or stay(s) (failed: \(outcome.failed))")
                }
                return outcome
            },
            drainParked: { await classifier.drainParkedDissolvedTrips() },
            classify: {
                await classifier.classifyAndAssembleTripsQueuedWithGates(
                    maxStaysPerCall: nil, gate: gate)
            },
            generateTitles: {},
            coverage: { try await classifier.homeAreaCoverage() },
            bumpChanges: {})
        _ = await HomeAreaHealing.healIfNeeded(defaults: healDefaults, stages: stages)
    }

    /// Run every scheduled pass up to `target`, then ingest the remaining
    /// fixes up to it without a pass.
    func advance(to target: Date) async {
        while tickIndex < ticks.count, ticks[tickIndex].time <= target {
            let tick = ticks[tickIndex]
            tickIndex += 1
            await pass(at: tick.time, heals: tick.heals)
        }
        now = max(now, target)
        await ingest(upTo: target)
    }

    func finish() async {
        await advance(to: Self.traceEnd)
        await pass(at: Self.traceEnd, heals: true)
    }

    // MARK: User actions

    @discardableResult
    private func insertHome(label: String, place: SAPlace, startedAt: Date) async throws -> UUID {
        let resolved = await GeocodeResolver.shared.resolve(
            latitude: place.lat, longitude: place.lon)
        let context = ModelContext(container)
        let home = Home(label: label, latitude: place.lat, longitude: place.lon,
                        radiusKm: 25, startedAt: startedAt)
        home.locality = resolved?.localityForStorage
        home.administrativeArea = resolved?.administrativeArea
        home.country = resolved?.country
        home.isoCountryCode = resolved?.isoCountryCode
        context.insert(home)
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()
        return home.id
    }

    /// Settings, Add Home, "Keep Both as a Second Home", at scenario time `at`.
    @discardableResult
    func declareHome(label: String, place: SAPlace, at time: Date) async throws -> UUID {
        // The app is open: its activation pass runs first.
        await pass(at: time)
        let homeID = try await insertHome(label: label, place: place, startedAt: time)
        // `applyHomeChange`: prime shapes and orbits, reconcile, then a full
        // pass when stays were reset. Its title stage is not run.
        _ = await classifier.homeAreaFingerprint()
        let classifier = self.classifier
        let outcome = await gate.runReturning(touching: [.home, .stay, .trip]) {
            await classifier.applyHomeChangeCore(homeID: homeID)
        }
        var followUp = "no follow-up pass"
        if outcome.resetCount > 0 {
            let committed = await classifier.classifyAndAssembleTripsQueuedWithGates(
                maxStaysPerCall: nil, gate: gate)
            followUp = "follow-up pass committed: \(committed)"
        }
        let stored = try ModelContext(container).fetch(FetchDescriptor<Home>())
            .first { $0.id == homeID }
        note("declared Home \"\(label)\" with startedAt = now; reconciliation \(outcome), "
             + "\(followUp); startedAt is now \(SAClock.stamp(stored?.startedAt))")
        // Settings heals right after the reconciliation settles.
        await heal()
        return homeID
    }

    /// Settings, swipe to delete a Home: `endedAt` = now and nothing else.
    func endHome(_ homeID: UUID, at time: Date) async throws {
        await pass(at: time)
        let context = ModelContext(container)
        guard let home = try context.fetch(FetchDescriptor<Home>()).first(where: { $0.id == homeID })
        else { throw SAError("the Home to end is missing") }
        home.endedAt = time
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()
        note("ended Home \"\(home.label)\" with endedAt = now")
    }

    /// The rename sheet in the trip detail, on the one open trip.
    func renameOpenTrip(_ name: String, at time: Date) async throws {
        await pass(at: time)
        let context = ModelContext(container)
        let open = try context.fetch(FetchDescriptor<Trip>()).filter { !$0.isComplete }
        guard open.count == 1, let trip = open.first else {
            throw SAError("expected one open trip to rename, found \(open.count)")
        }
        let stays = (trip.stays ?? []).count
        guard TripDetailView.applyRename(tripID: trip.id, tripIdentifier: trip.persistentModelID, newName: name, in: context) else {
            throw SAError("the rename did not save")
        }
        note("renamed the open trip (start \(SAClock.stamp(trip.startDate)), \(stays) stays) "
             + "to \"\(name)\"; userEdited is now \(trip.userEdited)")
    }

    /// List the stays that joined a trip from `time` on: what the trip holds
    /// for the days after a rename.
    func noteTripStays(since time: Date) throws {
        let stays = try ModelContext(container).fetch(FetchDescriptor<Stay>(
            sortBy: [SortDescriptor(\.startTime)]))
            .filter { $0.trip != nil && $0.startTime >= time }
        let listing = stays.map {
            String(format: "d%.2f %@ %ldmin %ld fix", SAClock.dayNumber($0.startTime),
                   $0.category.rawValue, $0.durationMinutes, $0.pingCount)
        }.joined(separator: "; ")
        note("trip members that started after \(SAClock.stamp(time)): \(stays.count)  \(listing)")
    }

    /// A photo import through the import lane, then cluster and classify as
    /// the import service does (no recent-stay reconsideration, no cap).
    func importPhotos(_ candidates: [ImportedPingCandidate]) async throws {
        await recorder.beginImportDedupSession()
        let accepted = try await recorder.recordImportedPings(candidates, source: .photoImport)
        try await recorder.saveImportBatch()
        await recorder.endImportDedupSession()
        _ = await clusterer.clusterUnprocessedPings()
        _ = await classifier.classifyAndAssembleTripsWithGates(
            reclassifyRecentStays: false, maxStaysPerCall: nil, gate: gate)
        note("imported \(accepted) photo fixes dated \(SAClock.stamp(candidates.first?.timestamp)) "
             + "to \(SAClock.stamp(candidates.last?.timestamp))")
    }

    // MARK: Reading the store

    private enum Region: String, CaseIterable {
        case bucharest = "Bucharest centre"
        case toulouse = "Toulouse centre"
        case elsewhere = "elsewhere"
    }

    private func region(_ latitude: Double, _ longitude: Double) -> Region {
        if bucharestShape.contains(latitude: latitude, longitude: longitude) { return .bucharest }
        if toulouseShape.contains(latitude: latitude, longitude: longitude) { return .toulouse }
        return .elsewhere
    }

    private static func describe(_ shape: HomeShape) -> String {
        switch shape.seed {
        case .urbanCentre(let id, let name):
            return String(format: "urban centre \"%@\" #%lld, %.0f km2, D* %.1f km",
                          name ?? "unnamed", id, shape.areaKm2, shape.areaEquivalentRadiusKm)
        case .fallbackDisc:
            return "fallback 1 km disc"
        }
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text.padding(toLength: max(width, text.count + 1), withPad: " ", startingAt: 0)
    }

    /// Record the table for one variant, or for one checkpoint inside it.
    func snapshot(_ title: String, closing: Bool = true) async throws {
        let context = ModelContext(container)
        let trips = try context.fetch(FetchDescriptor<Trip>()).sorted { $0.startDate < $1.startDate }
        let stays = try context.fetch(FetchDescriptor<Stay>(sortBy: [SortDescriptor(\.startTime)]))
        let homes = try context.fetch(FetchDescriptor<Home>()).sorted { $0.startedAt < $1.startedAt }
        var lines: [String] = []
        lines.append("")
        lines.append("=== \(title) ===")
        lines.append("at      \(SAClock.stamp(now))")
        for home in homes {
            lines.append("home    \(home.label): startedAt \(SAClock.stamp(home.startedAt)), "
                         + "endedAt \(SAClock.stamp(home.endedAt))")
        }
        lines.append("trips   \(trips.count)")
        var rows: [SATripRow] = []
        for (index, trip) in trips.enumerated() {
            let members = trip.stays ?? []
            let destinations = members.filter { $0.category == .destination }.count
            let transits = members.filter { $0.category == .transit }.count
            let days = trip.durationDays.map { "\($0)d" } ?? "-"
            let name = trip.customName.map { ", customName \"\($0)\"" } ?? ""
            let source = trip.sourceRaw == DataSource.liveSLC.rawValue ? "" : ", source \(trip.sourceRaw)"
            lines.append(String(
                format: "  %2ld  %@ -> %@  %@  %@  stays %ld (%ld dest, %ld transit)  [%@]  userEdited=%@  \"%@\"%@%@",
                index + 1, SAClock.stamp(trip.startDate), SAClock.stamp(trip.endDate), days,
                trip.isComplete ? "complete" : "open", members.count, destinations, transits,
                trip.countryCodes, trip.userEdited ? "yes" : "no", trip.destinationSummary,
                name, source))
            rows.append(SATripRow(
                startDay: SAClock.dayNumber(trip.startDate),
                endDay: trip.endDate.map(SAClock.dayNumber),
                isComplete: trip.isComplete, summary: trip.destinationSummary,
                countries: trip.countryCodes, stays: members.count,
                userEdited: trip.userEdited, customName: trip.customName))
        }

        // Stays by where they are and what state they are in.
        let columns = ["home", "routine", "dest in trip", "dest tripless", "transit in trip",
                       "transit tripless", "unclassified"]
        var matrix: [Region: [Int]] = [:]
        for stay in stays {
            let column: Int
            switch stay.category {
            case .home: column = 0
            case .routine: column = 1
            case .destination: column = stay.trip == nil ? 3 : 2
            case .transit: column = stay.trip == nil ? 5 : 4
            case .unclassified: column = 6
            }
            matrix[region(stay.centroidLatitude, stay.centroidLongitude),
                   default: Array(repeating: 0, count: columns.count)][column] += 1
        }
        lines.append("stays   \(stays.count) total; rows are where the stay is, columns its state")
        lines.append("        " + Self.pad("where", 17) + columns.map { Self.pad($0, 18) }.joined())
        for region in Region.allCases {
            let row = matrix[region] ?? Array(repeating: 0, count: columns.count)
            lines.append("        " + Self.pad(region.rawValue, 17)
                         + row.map { Self.pad(String($0), 18) }.joined())
        }

        // `.home` stays by nearest Home row.
        var nearest: [String: Int] = [:]
        for stay in stays where stay.category == .home {
            let label = homes.min {
                HomeOrbit.greatCircleKm($0.latitude, $0.longitude,
                                        stay.centroidLatitude, stay.centroidLongitude)
                    < HomeOrbit.greatCircleKm($1.latitude, $1.longitude,
                                              stay.centroidLatitude, stay.centroidLongitude)
            }?.label ?? "none"
            nearest[label, default: 0] += 1
        }
        lines.append(".home stays by nearest Home: "
                     + (nearest.isEmpty ? "none" : nearest.sorted { $0.key < $1.key }
                        .map { "\($0.key) \($0.value)" }.joined(separator: ", ")))
        let tripless = stays.filter { $0.trip == nil }
        let triplessDestinations = tripless.filter { $0.category == .destination }.count
        lines.append("tripless: destination \(triplessDestinations), "
                     + "transit \(tripless.filter { $0.category == .transit }.count), "
                     + "unclassified \(tripless.filter { $0.category == .unclassified }.count)")

        let liveHome = stays.filter { $0.category == .home && $0.source == .liveSLC }
        let measured = liveHome.filter {
            $0.pingCount >= 2 && $0.endTime.timeIntervalSince($0.startTime) >= 15 * 60
        }
        let single = liveHome.filter { $0.pingCount == 1 }
        lines.append("live .home stays \(liveHome.count): \(measured.count) with 2+ fixes and 15+ min "
                     + "(the ones that can bound a trip), \(single.count) single-fix")

        let suppressed = await classifier.suppressedGroups()
        lines.append("near-home activity (gate-suppressed groups): \(suppressed.count)"
                     + (suppressed.isEmpty ? "" : "  " + suppressed.map {
                         String(format: "d%.1f %@ %.1fh", SAClock.dayNumber($0.start),
                                $0.placeName ?? "?", $0.dwellHours)
                     }.joined(separator: "; ")))
        let learned = await classifier.learnedPlaces()
        lines.append("learned orbit discs: \(learned.count)"
                     + (learned.isEmpty ? "" : "  " + learned.map { place in
                         let owner = homes.first { $0.id == place.homeID }?.label ?? "?"
                         return String(format: "%@: %.3f,%.3f r %.1f km, %ld returns, first %@",
                                       owner, place.latitude, place.longitude, place.radiusKm,
                                       place.returnCount, SAClock.stamp(place.firstReturn))
                     }.joined(separator: "; ")))
        let dissolved = parked.all.sorted { $0.startDate < $1.startDate }
        lines.append("trips dissolved by healing (parked for restore): \(dissolved.count)"
                     + (dissolved.isEmpty ? "" : "  " + dissolved.map {
                         "\"\($0.displayName)\" \(SAClock.stamp($0.startDate))"
                     }.joined(separator: "; ")))

        let labels = try TravelDays.labels(container: container, now: now, fallbackZone: SAClock.utc)
        var travelDays: [Int: Int] = [:]
        for year in [2026, 2027, 2028] { travelDays[year] = TravelDays.count(labels, inYear: year) }
        lines.append("TravelDays labels: 2026 = \(travelDays[2026] ?? 0), "
                     + "2027 = \(travelDays[2027] ?? 0), 2028 = \(travelDays[2028] ?? 0) "
                     + "(counted as of the 'at' line)")

        if closing {
            var gaps24 = 0, gaps48 = 0, longest = 0.0
            for (previous, next) in zip(fixes, fixes.dropFirst()) {
                let hours = next.time.timeIntervalSince(previous.time) / 3600
                if hours > 24 { gaps24 += 1 }
                if hours > 48 { gaps48 += 1 }
                longest = max(longest, hours)
            }
            let span = Double(SATrace.lastDay - SATrace.firstDay + 1)
            lines.append(String(
                format: "trace   %ld live fixes over %.0f days (%.1f a day), gaps over 24 h: %ld, over 48 h: %ld, longest %.1f h",
                fixes.count, span, Double(fixes.count) / span, gaps24, gaps48, longest))
            lines.append("seeds   Bucharest: \(Self.describe(bucharestShape)); Toulouse: \(Self.describe(toulouseShape))")
            lines.append("run     \(passCount) pipeline passes, \(healChecks) healing checks "
                         + "(\(healRuns) found the home area changed and ran, moving \(healMoved) trips or stays)")
        }
        // A checkpoint lists what happened since the previous table; the
        // closing table lists everything.
        let shown = closing ? notes[...] : notes[notesShown...]
        notesShown = notes.count
        if !shown.isEmpty {
            lines.append(closing ? "events (whole run)" : "events since the previous table")
            lines.append(contentsOf: shown.map { "  " + $0 })
        }
        snapshots.append(SASnapshot(
            title: title, text: lines.joined(separator: "\n"), trips: rows,
            homeStartDays: Dictionary(homes.map { ($0.label, SAClock.dayNumber($0.startedAt)) },
                                      uniquingKeysWith: { first, _ in first }),
            homeStaysByHome: nearest, triplessDestinations: triplessDestinations,
            suppressedGroups: suppressed.count, learnedDiscs: learned.count,
            dissolvedTrips: dissolved.count, travelDays: travelDays))
    }
}

// MARK: - Variants

enum SAVariant: String, CaseIterable, Sendable {
    case v0, v1, v2, v3, v3b, v3c, v4, v5a, v5b, v6, v7, v7b, v7c, v8, v8b

    /// Just before the first French fix on day 0 (the airport, 12:42 local).
    static let arrival = SAClock.at(0, 12.6, SAClock.toulouse)
    /// The evening of day 45, at the flat, after Cahors and Encamp.
    static let lateDeclaration = SAClock.at(45, 20.5, SAClock.toulouse)
    /// The evening of day 150, back at the Bucharest home.
    static let finalReturn = SAClock.at(150, 22, SAClock.bucharest)
    /// The morning of day 150, still at the flat, before the first fix of the day.
    static let beforeLeaving = SAClock.at(150, 7, SAClock.toulouse)

    var title: String {
        switch self {
        case .v0: "V0 nothing declared: only the Bucharest Home"
        case .v1: "V1 second Home at the Toulouse flat, declared at arrival, never ended"
        case .v2: "V2 late declaration on day 45, the way Settings adds a Home"
        case .v3: "V3 as V1, Toulouse Home ended at the final return, then the Toulouse holiday"
        case .v3b: "V3b as V1, the user forgets to end the Toulouse Home, then the Toulouse holiday"
        case .v3c: "V3c as V1, Toulouse Home ended on the last morning at the flat, before leaving"
        case .v4: "V4 prehistory: a photo-imported Toulouse holiday from before every Home, then V1"
        case .v5a: "V5a sparse Bucharest weekend (one live fix, no visit), nothing declared"
        case .v5b: "V5b sparse Bucharest weekend (one live fix, no visit), Toulouse Home as V1"
        case .v6: "V6 as V2, but the open big trip is renamed (userEdited) before the late declaration"
        case .v7: "V7 as V1 with four same-day returns from L'Isle-Jourdain, 2 h each"
        case .v7b: "V7b as V1 with four same-day returns from Fontanes, 5 h each"
        case .v7c: "V7c as V7b, but every visit leaves one fix on the way out and one on the way back, each 36 min before the next fix"
        case .v8: "V8 as V1, no fix on the flight day and 48 h of silence after landing"
        case .v8b: "V8b nothing declared, no fix on the flight day and 48 h of silence after landing"
        }
    }

    var options: SATrace.Options {
        switch self {
        case .v5a, .v5b:
            return .init(sparseHomeWeekend: true)
        case .v7:
            return .init(dayTrips: Self.dayTrips(to: SAPlaces.isleJourdain, dwellHours: 2))
        case .v7b:
            return .init(dayTrips: Self.dayTrips(to: SAPlaces.fontanes, dwellHours: 5))
        case .v7c:
            return .init(dayTrips: SATrace.dayTripDays.map {
                .init(day: $0, place: SAPlaces.fontanes, dwellHours: 5, fixOnTheWay: false,
                      sparseWaypoints: true)
            })
        case .v8, .v8b:
            return .init(silentArrival: true)
        default:
            return .init()
        }
    }

    /// Visits 1 and 3 leave a fix on the way out; visits 2 and 4 do not.
    private static func dayTrips(to place: SAPlace, dwellHours: Double) -> [SATrace.DayTrip] {
        SATrace.dayTripDays.enumerated().map { index, day in
            .init(day: day, place: place, dwellHours: dwellHours, fixOnTheWay: index % 2 == 0)
        }
    }

    @MainActor
    func run(_ harness: SAHarness) async throws {
        let flat = SAPlaces.tlsFlat
        switch self {
        case .v0, .v5a, .v8b:
            break

        case .v1, .v5b, .v8:
            await harness.advance(to: Self.arrival)
            try await harness.declareHome(label: "Toulouse", place: flat, at: Self.arrival)

        case .v2:
            await harness.advance(to: Self.lateDeclaration)
            await harness.pass(at: Self.lateDeclaration)
            try await harness.snapshot("V2 checkpoint: day 45, before the declaration", closing: false)
            try await harness.declareHome(label: "Toulouse", place: flat, at: Self.lateDeclaration)
            try await harness.snapshot("V2 checkpoint: day 45, right after the declaration",
                                       closing: false)

        case .v3:
            await harness.advance(to: Self.arrival)
            let toulouse = try await harness.declareHome(
                label: "Toulouse", place: flat, at: Self.arrival)
            await harness.advance(to: Self.finalReturn)
            try await harness.endHome(toulouse, at: Self.finalReturn)

        case .v3c:
            await harness.advance(to: Self.arrival)
            let toulouse = try await harness.declareHome(
                label: "Toulouse", place: flat, at: Self.arrival)
            await harness.advance(to: Self.beforeLeaving)
            try await harness.endHome(toulouse, at: Self.beforeLeaving)

        case .v3b:
            await harness.advance(to: Self.arrival)
            try await harness.declareHome(label: "Toulouse", place: flat, at: Self.arrival)
            let eve = SAClock.at(231, 22, SAClock.bucharest)
            await harness.advance(to: eve)
            await harness.pass(at: eve)
            try await harness.snapshot("V3b checkpoint: day 231, the evening before the holiday",
                                       closing: false)

        case .v4:
            try await harness.importPhotos(SATrace.importedHoliday())
            await harness.heal()
            try await harness.snapshot("V4 checkpoint: after the photo import, before any live fix",
                                       closing: false)
            await harness.advance(to: Self.arrival)
            await harness.pass(at: Self.arrival)
            try await harness.snapshot("V4 checkpoint: day 0 on landing, before the declaration",
                                       closing: false)
            try await harness.declareHome(label: "Toulouse", place: flat, at: Self.arrival)
            try await harness.snapshot(
                "V4 checkpoint: day 0, after the declaration and its healing check", closing: false)

        case .v6:
            let renameTime = SAClock.at(44, 21, SAClock.toulouse)
            await harness.advance(to: renameTime)
            try await harness.renameOpenTrip("Semester", at: renameTime)
            await harness.advance(to: Self.lateDeclaration)
            try await harness.declareHome(label: "Toulouse", place: flat, at: Self.lateDeclaration)
            try harness.noteTripStays(since: renameTime)
            try await harness.snapshot("V6 checkpoint: day 45, right after the declaration",
                                       closing: false)

        case .v7, .v7b, .v7c:
            await harness.advance(to: Self.arrival)
            try await harness.declareHome(label: "Toulouse", place: flat, at: Self.arrival)
            let name = self == .v7 ? "V7" : (self == .v7b ? "V7b" : "V7c")
            for (index, day) in SATrace.dayTripDays.enumerated() {
                if index == 2 {
                    // The third return. The last fix of the day is at 23:00
                    // local; this pass runs before that night's healing check.
                    await harness.advance(to: SAClock.at(day, 20.9, SAClock.utc))
                    await harness.pass(at: SAClock.at(day, 23.2, SAClock.toulouse))
                    try await harness.snapshot(
                        "\(name) checkpoint: evening of visit 3 (day \(day)), before that night's healing check",
                        closing: false)
                }
                await harness.advance(to: SAClock.at(day + 1, 12.5, SAClock.utc))
                try await harness.snapshot(
                    "\(name) checkpoint: midday after visit \(index + 1) (day \(day + 1)), healing check done",
                    closing: false)
            }
        }
        await harness.finish()
        try await harness.snapshot(title)
    }
}

/// Runs each variant once per process. The first request starts all of them,
/// each on its own store, pipeline actors and gate, so the suite's wall time
/// is well under the sum of its variants.
@MainActor
private enum SARuns {
    private static var tasks: [SAVariant: Task<[SASnapshot], Error>] = [:]

    /// With `TEST_RUNNER_STUDY_ABROAD_SERIAL` set, a variant starts only when
    /// its own test asks for it: the way to run one test without the others.
    private static var startsAllAtOnce: Bool {
        let environment = ProcessInfo.processInfo.environment
        return (environment["STUDY_ABROAD_SERIAL"] ?? environment["TEST_RUNNER_STUDY_ABROAD_SERIAL"]
                ?? "").isEmpty
    }

    static func snapshots(for variant: SAVariant) async throws -> [SASnapshot] {
        let wanted = startsAllAtOnce ? SAVariant.allCases : [variant]
        for each in wanted where tasks[each] == nil {
            tasks[each] = Task { try await execute(each) }
        }
        guard let task = tasks[variant] else { throw SAError("no run for \(variant)") }
        return try await task.value
    }

    private static func execute(_ variant: SAVariant) async throws -> [SASnapshot] {
        // No calendar access: the pipeline's own decisions only.
        return try await CalendarEnricher.TestScope.$authorizationStatus.withValue(.notDetermined) {
            let harness = try await SAHarness.make(variant.options)
            defer { harness.tearDown() }
            try await variant.run(harness)
            return harness.snapshots
        }
    }
}

// MARK: - Output

enum SAReport {
    /// Prints to the test log and appends to the report file when asked.
    static func emit(_ text: String) {
        print(text)
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["TEST_RUNNER_STUDY_ABROAD_REPORT"]
                ?? environment["STUDY_ABROAD_REPORT"], !path.isEmpty,
              let data = (text + "\n").data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: path)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - Tests

@MainActor
@Suite("Study abroad scenario (characterization)", .serialized, IsolatedLineageDefaults())
struct StudyAbroadScenarioTests {

    private typealias P = SAPlaces

    /// The variants replay nine months through the whole pipeline, about a
    /// minute of CPU each, so they run only on request. `premises` always runs.
    nonisolated static var requested: Bool {
        let environment = ProcessInfo.processInfo.environment
        return ["STUDY_ABROAD_REPORT", "TEST_RUNNER_STUDY_ABROAD_REPORT",
                "STUDY_ABROAD", "TEST_RUNNER_STUDY_ABROAD"]
            .contains { !(environment[$0] ?? "").isEmpty }
    }
    nonisolated static let optIn: Comment =
        "Set TEST_RUNNER_STUDY_ABROAD=1 (or TEST_RUNNER_STUDY_ABROAD_REPORT=<file>) to run the scenario variants"

    /// Print every table of the variant and hand back the closing one.
    private func report(_ variant: SAVariant) async throws -> (all: [SASnapshot], closing: SASnapshot) {
        let snapshots = try await SARuns.snapshots(for: variant)
        for snapshot in snapshots { SAReport.emit(snapshot.text) }
        return (snapshots, try #require(snapshots.last))
    }

    // MARK: Premises

    @Test("premises: real home seeds resolve, and the trace's places sit where the scenario assumes")
    func premises() async throws {
        let bucharest = await HomeShapeProvider.shared.shape(
            latitude: P.bucHome.lat, longitude: P.bucHome.lon)
        let toulouse = await HomeShapeProvider.shared.shape(
            latitude: P.tlsFlat.lat, longitude: P.tlsFlat.lon)
        var lines = ["", "=== Premises: where each place sits ==="]
        lines.append("place".padding(toLength: 30, withPad: " ", startingAt: 0)
                     + "in Bucharest seed  km beyond  in Toulouse seed  km beyond  airport")
        for place in P.probes {
            let coordinate = CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon)
            lines.append(place.name.padding(toLength: 30, withPad: " ", startingAt: 0) + String(
                format: "%@  %9.1f  %@  %9.1f  %@",
                (bucharest.contains(latitude: place.lat, longitude: place.lon) ? "yes" : "no")
                    .padding(toLength: 14, withPad: " ", startingAt: 0),
                bucharest.distanceKm(toLatitude: place.lat, longitude: place.lon),
                (toulouse.contains(latitude: place.lat, longitude: place.lon) ? "yes" : "no")
                    .padding(toLength: 16, withPad: " ", startingAt: 0),
                toulouse.distanceKm(toLatitude: place.lat, longitude: place.lon),
                AirportDetector.shared.isNearAirport(coordinate) ? "yes" : "no"))
        }
        SAReport.emit(lines.joined(separator: "\n"))

        for place in P.bucharestLife {
            #expect(bucharest.contains(latitude: place.lat, longitude: place.lon),
                    "\(place.name) must be ordinary Bucharest life")
        }
        for place in P.toulouseLife {
            #expect(toulouse.contains(latitude: place.lat, longitude: place.lon),
                    "\(place.name) must be ordinary Toulouse life")
        }
    }

    // MARK: Variants
    //
    // Spans are whole scenario days in UTC ("d0→d60"); day 0 is the flight out.
    // These expectations describe the observed classification output.

    /// Cahors (day 18), Encamp (days 39 to 41), Montpellier (days 100 to 105).
    private static let excursions = ["d18→d18", "d39→d41", "d100→d105"]
    private static let holiday = "d232→d236"

    @Test("V0 nothing declared: only the Bucharest Home",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v0NothingDeclared() async throws {
        let run = try await report(.v0)
        // The weekend in Bucharest cuts the semester in two; the excursions sit inside.
        #expect(run.closing.spans == ["d0→d60", "d63→d150", Self.holiday])
        #expect(run.closing.travelDays == [2026: 0, 2027: 143, 2028: 11])
        #expect(run.closing.homeStaysByHome.keys.sorted() == ["Bucharest"])
    }

    @Test("V1 second Home at the Toulouse flat, declared at arrival, never ended",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v1SecondHomeAtArrival() async throws {
        let run = try await report(.v1)
        // The excursions are trips of their own; neither flight day nor the
        // later Toulouse holiday is travel.
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 0])
    }

    @Test("V2 late declaration on day 45, the way Settings adds a Home",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v2LateDeclaration() async throws {
        let run = try await report(.v2)
        let before = try #require(run.all.first)
        let after = try #require(run.all.dropFirst().first)
        #expect(before.spans == ["d0→open"])
        // The Home backdates to the return from Encamp, not to the arrival:
        // days 0 to 41 stay one completed trip with Cahors and Encamp inside.
        #expect(after.spans == ["d0→d41"])
        #expect(after.homeStartDays["Toulouse"].map { Int($0) } == 41)
        #expect(run.closing.spans == ["d0→d41", "d100→d105"])
        // Encamp lies in no metro area, so the trip names each village its
        // stays fall in. The station fix on the way to Cahors is a transit stop.
        #expect(run.closing.trips.first?.summary == "Cahors, Canillo, Les Bons, Encamp")
        #expect(before.trips.first?.summary == "Toulouse, Cahors, Canillo, Les Bons, Encamp")
        #expect(run.closing.travelDays == [2026: 0, 2027: 48, 2028: 0])
    }

    @Test("V3 as V1, Toulouse Home ended at the final return, then the Toulouse holiday",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v3EndedAtFinalReturn() async throws {
        let run = try await report(.v3)
        #expect(run.closing.spans == Self.excursions + [Self.holiday])
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 5])
    }

    @Test("V3b as V1, the user forgets to end the Toulouse Home, then the Toulouse holiday",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v3bNeverEnded() async throws {
        let run = try await report(.v3b)
        // The holiday is home time: no trip, no travel day.
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 0])
    }

    @Test("V3c as V1, Toulouse Home ended on the last morning at the flat, before leaving",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v3cEndedBeforeLeaving() async throws {
        let run = try await report(.v3c)
        // The last morning at the flat and the flight home become a one-day trip.
        #expect(run.closing.spans == Self.excursions + ["d150→d150", Self.holiday])
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 6])
    }

    @Test("V4 prehistory: a photo-imported Toulouse holiday from before every Home, then V1",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v4ImportedPrehistory() async throws {
        let run = try await report(.v4)
        try #require(run.all.count == 4)
        let imported = run.all[0], landing = run.all[1], declared = run.all[2]
        #expect(imported.trips.count == 1)
        #expect(imported.travelDays[2026] == 4)
        #expect(landing.trips.count == 1)
        // Declaring the Toulouse Home dissolves the 2026 holiday at the healing
        // check that follows the save; its stays become home stays.
        #expect(declared.trips.isEmpty)
        #expect(declared.dissolvedTrips == 1)
        #expect(declared.travelDays[2026] == 0)
        #expect(declared.homeStaysByHome["Toulouse"] == imported.trips.first?.stays)
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.dissolvedTrips == 1)
    }

    @Test("V5a sparse Bucharest weekend (one live fix, no visit), nothing declared",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v5aSparseWeekendNothingDeclared() async throws {
        let run = try await report(.v5a)
        // One fix at home does not bound a trip: the semester is one trip.
        #expect(run.closing.spans == ["d0→d150", Self.holiday])
        #expect(run.closing.travelDays == [2026: 0, 2027: 145, 2028: 11])
    }

    @Test("V5b sparse Bucharest weekend (one live fix, no visit), Toulouse Home as V1",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v5bSparseWeekendSecondHome() async throws {
        let run = try await report(.v5b)
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 0])
    }

    @Test("V6 as V2, but the open big trip is renamed (userEdited) before the late declaration",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v6UserEditedBigTrip() async throws {
        let run = try await report(.v6)
        let after = try #require(run.all.first)
        // The Home backdates as in V2, but no stay of the renamed trip is
        // reset: the trip stays open and no Toulouse stay is a home stay yet.
        #expect(after.spans == ["d0→open"])
        #expect(after.homeStartDays["Toulouse"].map { Int($0) } == 41)
        #expect(after.homeStaysByHome["Toulouse"] == nil)
        let big = try #require(run.closing.trips.first)
        // The trip keeps the evening at the flat that began before the
        // declaration: one stay with the short outing nearby, which the
        // night's silence extends past midnight UTC, so the trip ends on day 46.
        #expect(run.closing.spans == ["d0→d46", "d100→d105"])
        #expect(big.userEdited)
        #expect(big.customName == "Semester")
        #expect(run.closing.travelDays == [2026: 0, 2027: 53, 2028: 0])
    }

    @Test("V7 as V1 with four same-day returns from L'Isle-Jourdain, 2 h each",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v7IsleJourdainOrbit() async throws {
        let run = try await report(.v7)
        // Tables: after visit 1, after visit 2, evening of visit 3, after
        // visit 3, after visit 4, closing.
        try #require(run.all.count == 6)
        // Never a trip: visits 1 and 2 are near-home activity, and the third
        // return teaches a disc that turns all of them into home stays.
        #expect(run.all.allSatisfy { !$0.spans.contains { $0.hasPrefix("d25") || $0.hasPrefix("d53") } })
        #expect(run.all[0].suppressedGroups == 1)
        #expect(run.all[1].suppressedGroups == 2)
        #expect(run.all[1].learnedDiscs == 0)
        #expect(run.all[2].learnedDiscs == 1)
        #expect(run.all[2].triplessDestinations == 2)
        #expect(run.all[3].suppressedGroups == 0)
        #expect(run.all[3].triplessDestinations == 0)
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.learnedDiscs == 1)
        #expect(run.closing.dissolvedTrips == 0)
    }

    @Test("V7b as V1 with four same-day returns from Fontanes, 5 h each",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v7bFontanesOrbit() async throws {
        let run = try await report(.v7b)
        // Tables: after visit 1, after visit 2, evening of visit 3, after
        // visit 3, after visit 4, closing.
        try #require(run.all.count == 6)
        // Visits 1 and 2 are trips. The third return teaches a disc; by that
        // evening's pass visit 3 is a destination stay with no trip, and that
        // night's healing makes it home and dissolves both earlier visits: a
        // fix on the way (visits 1 and 3) is a transit stop and keeps no trip.
        // Visit 4 is home time.
        #expect(run.all[0].spans == ["d18→d18", "d25→d25"])
        #expect(run.all[1].spans == ["d18→d18", "d25→d25", "d39→d41", "d53→d53"])
        #expect(run.all[2].spans == run.all[1].spans)
        #expect(run.all[2].triplessDestinations == 1)
        #expect(run.all[2].learnedDiscs == 1)
        #expect(run.all[3].spans == ["d18→d18", "d39→d41"])
        #expect(run.all[3].dissolvedTrips == 2)
        #expect(run.all[4].spans == Self.excursions)
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.dissolvedTrips == 2)
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 0])
    }

    @Test("V7c as V7b, but every visit leaves one fix on the way out and one on the way back, each 36 min before the next fix",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v7cSparseWaypoints() async throws {
        let run = try await report(.v7c)
        try #require(run.all.count == 6)
        // The two single-fix stays on the way get about 18 minutes each from
        // the clusterer's midpoint extension, which meets the orbit's 30-minute
        // dwell floor: the waypoint earns a disc of its own on the third
        // return, and healing then dissolves BOTH earlier Fontanes trips.
        #expect(run.all[0].spans == ["d18→d18", "d25→d25"])
        #expect(run.all[1].spans == ["d18→d18", "d25→d25", "d39→d41", "d53→d53"])
        #expect(run.all[2].learnedDiscs == 2)
        #expect(run.all[3].spans == ["d18→d18", "d39→d41"])
        #expect(run.all[3].dissolvedTrips == 2)
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.learnedDiscs == 2)
        #expect(run.closing.dissolvedTrips == 2)
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 0])
    }

    @Test("V8 as V1, no fix on the flight day and 48 h of silence after landing",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v8SilentArrival() async throws {
        let run = try await report(.v8)
        #expect(run.closing.spans == Self.excursions)
        #expect(run.closing.travelDays == [2026: 0, 2027: 10, 2028: 0])
    }

    @Test("V8b nothing declared, no fix on the flight day and 48 h of silence after landing",
          .enabled(if: StudyAbroadScenarioTests.requested, StudyAbroadScenarioTests.optIn))
    func v8bSilentArrivalNothingDeclared() async throws {
        let run = try await report(.v8b)
        // The trip starts with the first Toulouse fix, two days after landing.
        #expect(run.closing.spans == ["d2→d60", "d63→d150", Self.holiday])
        #expect(run.closing.travelDays == [2026: 0, 2027: 141, 2028: 11])
    }
}
