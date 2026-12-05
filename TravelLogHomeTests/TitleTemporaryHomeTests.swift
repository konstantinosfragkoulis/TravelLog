//
//  TitleTemporaryHomeTests.swift
//  TravelLogTests
//
//  A temporary home keeps its place out of trip names for its own dates
//  only. The home stays it owns do not feed the 180-day window that
//  real-home stays feed, and a store with no temporary home builds the
//  home-place index it always built.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Trip names around a temporary home")
struct TitleTemporaryHomeTests {

    private typealias Place = (latitude: Double, longitude: Double)
    private static let calden: Place = (44.3, 12.9)
    private static let elara: Place = (46.5, 2.5)

    private let base = Date(timeIntervalSinceReferenceDate: 777_017_600)

    private func day(_ offset: Double) -> Date {
        base.addingTimeInterval(offset * 86_400)
    }

    /// `owner` is the temporary home that recorded the stay, as the
    /// classifier stamps a home stay inside its dates and outside a real
    /// Home's area.
    @discardableResult
    private func homeStay(
        _ context: ModelContext, day offset: Double, at place: Place, metro: String?,
        by owner: UUID? = nil
    ) -> Stay {
        let stay = Stay(
            startTime: day(offset), endTime: day(offset).addingTimeInterval(8 * 3_600),
            centroidLatitude: place.latitude, centroidLongitude: place.longitude,
            h3IndexRes6: "home-\(offset)", pingCount: 3, distanceFromHomeKm: 0, pingIDs: [])
        context.insert(stay)
        stay.category = .home
        stay.temporaryHomeID = owner
        stay.metroName = metro
        return stay
    }

    /// A completed trip whose destinations carry `names`, in visit order,
    /// three hours each unless `hours` says otherwise.
    private func trip(
        _ context: ModelContext, from start: Double, to end: Double, visiting names: [String],
        hours: [Double]? = nil
    ) throws -> Trip {
        let trip = Trip(startDate: day(start))
        trip.endDate = day(end)
        trip.isComplete = true
        context.insert(trip)
        var begin = day(start)
        for (index, name) in names.enumerated() {
            let length = (hours?[index] ?? 3) * 3_600
            defer { begin = begin.addingTimeInterval(length + 3_600) }
            let stay = Stay(
                startTime: begin, endTime: begin.addingTimeInterval(length),
                centroidLatitude: 46.3, centroidLongitude: 3.3,
                h3IndexRes6: "trip-\(start)-\(index)", pingCount: 2,
                distanceFromHomeKm: 100, pingIDs: [])
            context.insert(stay)
            stay.category = .destination
            stay.metroName = name
            stay.orderInTrip = index
            stay.trip = trip
        }
        try context.save()
        return trip
    }

    /// The name the trip card shows on a device without a generated title.
    private func summary(of trip: Trip) -> String {
        #expect(trip.recomputeSummary())
        return trip.destinationSummary
    }

    /// Calden is home throughout (the Home row's own locality is the suburb,
    /// so "Calden" comes from home stays only). Port Elara is a temporary home
    /// from day 200 to day 350, with one visit home on day 260.
    private func seedSemester(_ context: ModelContext) throws {
        let home = Home(
            label: "Home", latitude: Self.calden.latitude, longitude: Self.calden.longitude,
            startedAt: day(-1_000))
        home.locality = "Néa Sampléa"
        context.insert(home)
        homeStay(context, day: 0, at: Self.calden, metro: "Calden")
        homeStay(context, day: 260, at: Self.calden, metro: "Calden")

        let temporary = TemporaryHome(
            label: "Semester", latitude: Self.elara.latitude, longitude: Self.elara.longitude,
            startedAt: day(200), endedAt: day(350))
        temporary.locality = "Port Elara"
        context.insert(temporary)
        for offset in [201.0, 300, 349] {
            homeStay(context, day: offset, at: Self.elara, metro: "Port Elara", by: temporary.id)
        }
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()
    }

    // MARK: - Inside the dates

    @Test("a trip inside the temporary home's dates drops the base's name when it went somewhere else too")
    func tripInsideDatesDropsBaseName() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        let weekend = try trip(context, from: 220, to: 223, visiting: ["Port Elara", "Kostavo"])
        #expect(summary(of: weekend) == "Kostavo")
    }

    @Test("a trip inside the temporary home's dates keeps the base's name when it is the only place")
    func tripInsideDatesKeepsOnlyName() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        let errand = try trip(context, from: 230, to: 231, visiting: ["Port Elara"])
        #expect(summary(of: errand) == "Port Elara")
    }

    @Test("a trip that straddles the temporary home's start or end drops the base's name")
    func tripOverlappingDatesDropsBaseName() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        let arriving = try trip(context, from: 198, to: 202, visiting: ["Port Elara", "Kostavo"])
        let leaving = try trip(context, from: 349.5, to: 352, visiting: ["Port Elara", "Kostavo"])
        #expect(summary(of: arriving) == "Kostavo")
        #expect(summary(of: leaving) == "Kostavo")
    }

    // MARK: - A trip at the base

    /// The home place names the title paths use for `trip`.
    private func titleHomeNames(of trip: Trip, in context: ModelContext) -> [String]? {
        (try? TripTitleStore.homePlaceNames(for: trip, in: context))?.sorted()
    }

    @Test("a trip that spent most of its time at the base keeps the base in its place list, and the title paths stop treating the base as a home place for it")
    func tripMostlyAtTheBaseKeepsTheBaseName() async throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        // A trip the declaration kept whole: 30 hours in Port Elara, 3 in Kostavo.
        let kept = try trip(context, from: 220, to: 223, visiting: ["Port Elara", "Kostavo"],
                            hours: [30, 3])
        #expect(summary(of: kept) == "Port Elara, Kostavo")
        #expect(titleHomeNames(of: kept, in: context) == ["calden", "nea samplea"])
    }

    @Test("a side trip from the base still drops a short stop named like the base, in the place list and in the title paths")
    func sideTripStillDropsAShortStopNamedLikeTheBase() async throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        // An hour at a station in the Port Elara metro on the way to Kostavo.
        let side = try trip(context, from: 220, to: 223, visiting: ["Port Elara", "Kostavo"],
                            hours: [1, 30])
        #expect(summary(of: side) == "Kostavo")
        #expect(titleHomeNames(of: side, in: context) == ["calden", "nea samplea", "port elara"])
    }

    @Test("the real home's name is dropped from a trip however much of the trip was spent there, with a temporary home in the store")
    func realHomeNameIsDroppedWhateverItsShare() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        // Inside the temporary home's dates, 40 days from the visit home on day 260.
        let nearHome = try trip(context, from: 300.5, to: 303, visiting: ["Calden", "Marenza"],
                                hours: [30, 3])
        #expect(summary(of: nearHome) == "Marenza")
    }

    @Test("with no temporary home the home names are the same whatever the trip's destinations are")
    func noTemporaryHomeIgnoresTheDestinations() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        let elara = Home(
            label: "Port Elara", latitude: Self.elara.latitude, longitude: Self.elara.longitude,
            startedAt: day(200))
        elara.locality = "Port Elara"
        context.insert(elara)
        homeStay(context, day: 201, at: Self.elara, metro: "Port Elara")
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()

        let plain = try TripTitleStore.homePlaceNames(
            tripStart: day(220), tripEnd: day(223), in: context)
        let atHome = try TripTitleStore.homePlaceNames(
            tripStart: day(220), tripEnd: day(223),
            destinations: { [("Port Elara", 1_800), ("Kostavo", 180)] }, in: context)
        #expect(plain == ["port elara"])
        #expect(atHome == plain)
        // A trip that is nearly all Port Elara still loses the real home's name.
        let mostly = try trip(context, from: 220, to: 223, visiting: ["Port Elara", "Kostavo"],
                              hours: [30, 3])
        #expect(summary(of: mostly) == "Kostavo")
    }

    // MARK: - Outside the dates

    @Test("a trip 60 days before the temporary home starts keeps the base's name")
    func tripBeforeStartKeepsBaseName() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        let flatHunting = try trip(context, from: 137, to: 140, visiting: ["Port Elara", "Kostavo"])
        #expect(summary(of: flatHunting) == "Port Elara, Kostavo")
        let names = try TripTitleStore.homePlaceNames(
            tripStart: day(137), tripEnd: day(140), in: context)
        #expect(!names.contains("port elara"))
    }

    @Test("a trip 60 days after the temporary home ends keeps the base's name")
    func tripAfterEndKeepsBaseName() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        let reunion = try trip(context, from: 410, to: 413, visiting: ["Port Elara", "Kostavo"])
        #expect(summary(of: reunion) == "Port Elara, Kostavo")
        let names = try TripTitleStore.homePlaceNames(
            tripStart: day(410), tripEnd: day(413), in: context)
        #expect(!names.contains("port elara"))
    }

    // MARK: - Recorded owner

    /// A Port Elara home stay on day 210, inside the dates, that the real Home
    /// recorded (nil) or whose recorded owner has no row here.
    @Test("a home stay at the base is named by its record, never the nearest centre: the real Home's feeds the 180-day window, an unsynced owner's names nothing",
          arguments: [false, true])
    func homeStayAtTheBaseReadsItsRecord(unsynced: Bool) throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        homeStay(context, day: 210, at: Self.elara, metro: "Port Elara", by: unsynced ? UUID() : nil)
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()

        // 73 days before the stay, outside the temporary home's dates.
        let names = try TripTitleStore.homePlaceNames(
            tripStart: day(137), tripEnd: day(140), in: context)
        #expect(names.contains("port elara") == !unsynced)
    }

    // MARK: - The real Home

    @Test("real-home stays still keep their name out of trips within 180 days, with a temporary home in the store")
    func realHomePaddingIsUnchanged() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        try seedSemester(context)
        // 100 days after the day-0 home stay.
        let spring = try trip(context, from: 100, to: 102, visiting: ["Calden", "Marenza"])
        // 140 days after the visit home on day 260, which lies inside the
        // temporary home's dates and is still the real Home's stay.
        let afterVisit = try trip(context, from: 400, to: 402, visiting: ["Calden", "Marenza"])
        // 200 days after that visit: outside the window.
        let muchLater = try trip(context, from: 460, to: 462, visiting: ["Calden", "Marenza"])
        #expect(summary(of: spring) == "Marenza")
        #expect(summary(of: afterVisit) == "Marenza")
        #expect(summary(of: muchLater) == "Calden, Marenza")
    }

    // MARK: - No temporary home

    /// The rule before temporary homes, read straight from the rows: every
    /// home stay within 180 days of the trip, plus every Home whose era
    /// overlaps it.
    private func namesBeforeTemporaryHomes(
        tripStart: Date, tripEnd: Date, in context: ModelContext
    ) throws -> Set<String> {
        let padding: TimeInterval = 180 * 86_400
        var names = Set<String>()
        for stay in try context.fetch(FetchDescriptor<Stay>()) where stay.category == .home {
            guard let name = stay.placeGroupName,
                  stay.startTime >= tripStart.addingTimeInterval(-padding),
                  stay.startTime <= tripEnd.addingTimeInterval(padding) else { continue }
            names.insert(TripTitleStore.normalizedPlaceName(name))
        }
        for home in try context.fetch(FetchDescriptor<Home>()) {
            guard let locality = home.locality, home.startedAt <= tripEnd,
                  (home.endedAt ?? .distantFuture) >= tripStart else { continue }
            names.insert(TripTitleStore.normalizedPlaceName(locality))
        }
        names.remove("")
        return names
    }

    @Test("with no temporary home every trip window gets the home names it got before")
    func noTemporaryHomeMatchesTheOldRule() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        // The same places as the semester, declared the old way: Port Elara
        // as a second Home that ended.
        let calden = Home(
            label: "Home", latitude: Self.calden.latitude, longitude: Self.calden.longitude,
            startedAt: day(-1_000))
        calden.locality = "Néa Sampléa"
        context.insert(calden)
        let elara = Home(
            label: "Port Elara", latitude: Self.elara.latitude, longitude: Self.elara.longitude,
            startedAt: day(200))
        elara.locality = "Port Elara"
        elara.endedAt = day(350)
        context.insert(elara)
        context.insert(Home(label: "Unnamed", latitude: 0, longitude: 0, startedAt: day(-50)))
        homeStay(context, day: 0, at: Self.calden, metro: "Calden")
        homeStay(context, day: 260, at: Self.calden, metro: "Calden")
        homeStay(context, day: 270, at: Self.calden, metro: nil)
        for offset in [201.0, 300, 349] {
            homeStay(context, day: offset, at: Self.elara, metro: "Port Elara")
        }
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()

        var distinct = Set<Set<String>>()
        for start in stride(from: -400.0, through: 800, by: 20) {
            for length in [0.0, 3, 45] {
                let tripStart = day(start)
                let tripEnd = day(start + length)
                let names = try TripTitleStore.homePlaceNames(
                    tripStart: tripStart, tripEnd: tripEnd, in: context)
                let expected = try namesBeforeTemporaryHomes(
                    tripStart: tripStart, tripEnd: tripEnd, in: context)
                #expect(names == expected, "trip from day \(start) for \(length) days")
                distinct.insert(names)
            }
        }
        // The matrix crosses every combination the store can produce.
        #expect(distinct.contains(["nea samplea"]))
        #expect(distinct.contains(["nea samplea", "calden"]))
        #expect(distinct.contains(["nea samplea", "calden", "port elara"]))
        #expect(distinct.contains(["nea samplea", "port elara"]))
    }

    // MARK: - Invalidation

    @Test("ending a temporary home early takes its place name back out of later trips once the change is published")
    func temporaryHomeEditInvalidatesIndex() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        let temporary = TemporaryHome(
            label: "Semester", latitude: Self.elara.latitude, longitude: Self.elara.longitude,
            startedAt: day(200), endedAt: day(350))
        temporary.locality = "Port Elara"
        context.insert(temporary)
        try context.save()
        TripTitleStore.invalidateHomePlaceIndex()

        // With no home stay yet, the row's own place name already applies.
        #expect(try TripTitleStore.homePlaceNames(
            tripStart: day(220), tripEnd: day(223), in: context) == ["port elara"])

        temporary.endedAt = day(210)
        try context.save()
        StoreChangeTracker(forTesting: ()).bump(.temporaryHome)

        #expect(try TripTitleStore.homePlaceNames(
            tripStart: day(220), tripEnd: day(223), in: context).isEmpty)
    }
}
