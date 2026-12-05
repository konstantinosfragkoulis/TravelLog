//
//  HomeAnchorTests.swift
//  TravelLogTests
//
//  Pins the anchor list classification and attribution read: which rows it
//  returns and as what kind, removed rows, the inclusive date
//  window, and the `TemporaryHome` model's own date and label rules.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Home anchors")
struct HomeAnchorTests {

    private let base = Date(timeIntervalSince1970: 1_703_024_000)
    private let day: TimeInterval = 86_400

    private let calden = (lat: 44.30, lon: 12.90)
    private let elara = (lat: 46.50, lon: 2.50)
    private let mirrow = (lat: 46.45, lon: 2.45)

    private func anchor(
        _ kind: HomeAnchor.Kind, id: UUID = UUID(),
        at place: (lat: Double, lon: Double),
        from start: Date, to end: Date? = nil
    ) -> HomeAnchor {
        HomeAnchor(
            id: id, kind: kind, label: "", latitude: place.lat, longitude: place.lon,
            radiusKm: 25, locality: nil, isoCountryCode: nil, startedAt: start, endedAt: end)
    }

    private func temporaryHome(
        id: UUID, label: String, modifiedAt: Date, createdAt: Date
    ) -> TemporaryHome {
        let row = TemporaryHome(
            label: label, latitude: elara.lat, longitude: elara.lon, startedAt: base)
        row.id = id
        row.modifiedAt = modifiedAt
        row.createdAt = createdAt
        return row
    }

    // MARK: - fetch

    @Test("fetch returns every Home as a home anchor and every temporary home as a temporary anchor, with their stored fields")
    func fetchReturnsBothKinds() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let ended = Home(label: "Old Flat", latitude: 45.10, longitude: 3.10,
                         radiusKm: 30, startedAt: base.addingTimeInterval(-400 * day))
        ended.endedAt = base.addingTimeInterval(-200 * day)
        let current = Home(label: "", latitude: calden.lat, longitude: calden.lon,
                           radiusKm: 25, startedAt: base.addingTimeInterval(-200 * day))
        current.locality = "Calden"
        current.isoCountryCode = "IT"
        let semester = TemporaryHome(
            label: "Semester", latitude: elara.lat, longitude: elara.lon,
            startedAt: base, endedAt: base.addingTimeInterval(150 * day))
        semester.locality = "Port Elara"
        semester.isoCountryCode = "FR"
        semester.radiusKm = 12
        context.insert(ended)
        context.insert(current)
        context.insert(semester)
        try context.save()

        let anchors = try HomeAnchors.fetch(in: ModelContext(container))

        #expect(anchors.count == 3)
        let byID = Dictionary(uniqueKeysWithValues: anchors.map { ($0.id, $0) })
        #expect(byID[ended.id]?.kind == .home, "an ended Home is still returned; callers apply windows")
        #expect(byID[ended.id]?.endedAt == base.addingTimeInterval(-200 * day))
        #expect(byID[current.id] == HomeAnchor(
            id: current.id, kind: .home, label: "", latitude: calden.lat, longitude: calden.lon,
            radiusKm: 25, locality: "Calden", isoCountryCode: "IT",
            startedAt: base.addingTimeInterval(-200 * day), endedAt: nil))
        #expect(byID[semester.id] == HomeAnchor(
            id: semester.id, kind: .temporary, label: "Semester",
            latitude: elara.lat, longitude: elara.lon,
            radiusKm: 12, locality: "Port Elara", isoCountryCode: "FR",
            startedAt: base, endedAt: base.addingTimeInterval(150 * day)))
        #expect(byID[semester.id]?.isTemporary == true)
        #expect(byID[current.id]?.isTemporary == false)
        #expect(try HomeAnchors.temporaryHomes(in: ModelContext(container)).map(\.id) == [semester.id])
    }

    @Test("with no temporary home, fetch returns exactly the Home rows and temporaryHomes is empty")
    func fetchWithoutTemporaryHomes() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let home = Home(label: "Home", latitude: calden.lat, longitude: calden.lon,
                        radiusKm: 25, startedAt: base)
        context.insert(home)
        try context.save()

        let anchors = try HomeAnchors.fetch(in: context)
        #expect(anchors.map(\.id) == [home.id])
        #expect(anchors.allSatisfy { $0.kind == .home })
        #expect(try HomeAnchors.temporaryHomes(in: context).isEmpty)
    }

    @Test("temporary homes come back ordered by start date")
    func temporaryHomesAreOrderedByStart() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let later = TemporaryHome(label: "Later", latitude: elara.lat, longitude: elara.lon,
                                  startedAt: base.addingTimeInterval(300 * day))
        let earlier = TemporaryHome(label: "Earlier", latitude: mirrow.lat, longitude: mirrow.lon,
                                    startedAt: base)
        context.insert(later)
        context.insert(earlier)
        try context.save()

        #expect(try HomeAnchors.temporaryHomes(in: context).map(\.label) == ["Earlier", "Later"])
    }

    // MARK: - Identity

    @Test("different ids are different temporary homes")
    func differentIDsStayApart() {
        let first = temporaryHome(id: UUID(), label: "Same", modifiedAt: base, createdAt: base)
        let other = temporaryHome(id: UUID(), label: "Same", modifiedAt: base, createdAt: base)
        #expect(HomeAnchors.collapsingTwins([first, other]).count == 2)
        #expect(HomeAnchors.collapsingTwins([other, first]).count == 2)
    }

    // MARK: - Removal

    @Test("a removed temporary home is not read while other ids still are, and reading deletes nothing")
    func removedIDIsDropped() throws {
        let removedID = UUID()
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let tombstone = temporaryHome(
            id: removedID, label: "Semester", modifiedAt: base, createdAt: base)
        tombstone.removedAt = base
        let other = temporaryHome(id: UUID(), label: "Other", modifiedAt: base, createdAt: base)
        context.insert(tombstone)
        context.insert(other)
        try context.save()

        let reader = ModelContext(container)
        let rows = try reader.fetch(FetchDescriptor<TemporaryHome>())
        #expect(HomeAnchors.collapsingTwins(rows).map(\.id) == [other.id])
        #expect(try HomeAnchors.temporaryHomes(in: reader).map(\.id) == [other.id])
        #expect(try HomeAnchors.fetch(in: reader).map(\.id) == [other.id])
        #expect(HomeAnchors.removedIDs(rows) == [removedID])
        #expect(try reader.fetchCount(FetchDescriptor<TemporaryHome>()) == 2,
                "reading never deletes a removed row")
        #expect(!reader.hasChanges)
    }

    @Test("removedTwins gives each removed row and never a live one, the same in either order")
    func removedRowsAreListed() {
        let removed = temporaryHome(id: UUID(), label: "A", modifiedAt: base, createdAt: base)
        removed.removedAt = base.addingTimeInterval(day)
        let live = temporaryHome(
            id: UUID(), label: "Live", modifiedAt: base.addingTimeInterval(9 * day), createdAt: base)
        let unrelated = temporaryHome(id: UUID(), label: "Other", modifiedAt: base, createdAt: base)

        #expect(HomeAnchors.removedTwins([removed, live, unrelated]).map(\.label) == ["A"])
        #expect(HomeAnchors.removedTwins([unrelated, live, removed]).map(\.label) == ["A"])
        #expect(HomeAnchors.removedIDs([removed, live, unrelated]) == [removed.id])
        #expect(HomeAnchors.removedTwins([live, unrelated]).isEmpty)
        #expect(HomeAnchors.removedIDs([live, unrelated]).isEmpty)
    }

    // MARK: - covers

    @Test("covers is inclusive at both ends and false outside them")
    func coversIsInclusive() {
        let end = base.addingTimeInterval(100 * day)
        let dated = anchor(.temporary, at: elara, from: base, to: end)
        #expect(!dated.covers(base.addingTimeInterval(-1)))
        #expect(dated.covers(base))
        #expect(dated.covers(base.addingTimeInterval(50 * day)))
        #expect(dated.covers(end))
        #expect(!dated.covers(end.addingTimeInterval(1)))
    }

    // MARK: - TemporaryHome

    @Test("isActive is true from the start instant through the end instant, and open-ended without an end")
    func temporaryHomeIsActive() {
        let end = base.addingTimeInterval(120 * day)
        let dated = TemporaryHome(
            label: "Semester", latitude: elara.lat, longitude: elara.lon,
            startedAt: base, endedAt: end)
        #expect(!dated.isActive(at: base.addingTimeInterval(-1)), "a future start is not active yet")
        #expect(dated.isActive(at: base))
        #expect(dated.isActive(at: base.addingTimeInterval(60 * day)))
        #expect(dated.isActive(at: end))
        #expect(!dated.isActive(at: end.addingTimeInterval(1)))

        let openEnded = TemporaryHome(
            label: "Semester", latitude: elara.lat, longitude: elara.lon, startedAt: base)
        #expect(openEnded.isActive(at: base.addingTimeInterval(10_000 * day)))
        #expect(!openEnded.isActive(at: base.addingTimeInterval(-day)))
    }

    @Test("displayLabel is the user's label, else the place name, else the default name")
    func temporaryHomeDisplayLabelFallbacks() {
        let english = Locale(identifier: "en")
        let row = TemporaryHome(
            label: "Semester", latitude: elara.lat, longitude: elara.lon, startedAt: base)
        row.locality = "Port Elara"
        #expect(row.displayLabel(locale: english) == "Semester")

        row.label = ""
        #expect(row.displayLabel(locale: english) == "Port Elara")

        row.locality = ""
        #expect(row.displayLabel(locale: english) == "Temporary Home")

        row.locality = nil
        #expect(row.displayLabel(locale: english) == "Temporary Home")
    }
}
