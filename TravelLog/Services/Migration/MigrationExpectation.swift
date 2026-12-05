//
//  MigrationExpectation.swift
//  TravelLog
//
//  What staging must hold after the build and the strict import, worked out
//  a second time straight from the post-manifest rows (plan 1.5): stages 1-3
//  and the importer's NaN quarantine, written independently of
//  `LegacyV15Builder` and `MigrationDuplicates`, in the staging store's own
//  terms (snake_case columns, SQLite values). The verifier compares staging
//  and the archive against it.
//
//  Shared with the build on purpose, as the spec itself: main's title
//  selection (`BackupLocalizedTitle.selected`), a merged trip's destination
//  summary (`LegacyV15Builder.UnionSummary`, main's `Trip.summaryNames`),
//  `DataSource.decode` and `BackupNaturalKey.id`.
//
//  Ships in the migration release only.
//

import Foundation

nonisolated struct MigrationExpectation: Sendable {
    typealias Value = LegacyStoreGateway.Value

    /// One table's expected rows, keyed by the identity column.
    struct Table: Sendable {
        var entity: BackupEntity
        /// Compared columns, in `values` order.
        var columns: [String]
        /// `id`, or the natural key (`h3_index`, `year`).
        var identityColumn: String
        var rows: [SQLValue: [SQLValue]] = [:]
        /// Every post-manifest row: its `_pk` and identity value.
        var postRows: [(pk: Int64, identity: SQLValue)] = []
    }

    struct ArchiveKey: Hashable, Sendable {
        var entity: String
        /// The post-manifest row (builder lines).
        var pk: Int64?
        /// The record's id (importer lines).
        var id: UUID?
        var reason: String
    }

    var tables: [BackupEntity: Table] = [:]
    /// Every archive line the run must have written, with its multiplicity.
    var archive: [ArchiveKey: Int] = [:]
    /// The payload each builder line must carry (the post-manifest row).
    var archivedRows: [ArchiveKey: [String: Value]] = [:]

    static func compute(post: LegacyManifest) throws(MigrationCheckError) -> MigrationExpectation {
        do {
            var work = Work(post: post)
            try work.run()
            return work.expectation
        } catch {
            throw MigrationCheckError(error)
        }
    }

    // MARK: - Working it out

    private struct Draft {
        var pk: Int64
        var values: [String: Value]

        func uuid(_ key: String) -> UUID? { if case .uuid(let v)? = values[key] { v } else { nil } }
        func date(_ key: String) -> Double? { if case .date(let bits)? = values[key] { Double(bitPattern: bits) } else { nil } }
        func string(_ key: String) -> String? { if case .string(let v)? = values[key] { v } else { nil } }
        func bool(_ key: String) -> Bool { if case .bool(true)? = values[key] { true } else { false } }
        func int(_ key: String) -> Int64? { if case .int(let v)? = values[key] { v } else { nil } }
        var parent: (pk: Int64, id: UUID?)? { if case .reference(let pk, let id)? = values["trip"] { (pk, id) } else { nil } }
    }

    private struct Work {
        let post: LegacyManifest
        var expectation = MigrationExpectation()
        /// Surviving rows per entity, as they will be imported.
        var survivors: [BackupEntity: [Draft]] = [:]

        init(post: LegacyManifest) { self.post = post }

        /// A builder line: the post-manifest row, in full and unchanged.
        mutating func archived(_ entity: BackupEntity, _ row: Draft, _ reason: MigrationArchiveReason) {
            let key = ArchiveKey(entity: entity.rawValue, pk: row.pk, id: nil, reason: reason.rawValue)
            expectation.archive[key, default: 0] += 1
            expectation.archivedRows[key] = row.values
        }

        mutating func quarantined(_ entity: BackupEntity, id: UUID, _ reason: MigrationArchiveReason) {
            expectation.archive[ArchiveKey(entity: entity.rawValue, pk: nil, id: id, reason: reason.rawValue), default: 0] += 1
        }

        func drafts(_ entity: BackupEntity) throws -> [Draft] {
            try post.rows(of: entity).map { Draft(pk: $0.pk, values: $0.values) }
        }

        mutating func run() throws {
            for entity in BackupEntity.allCases {
                switch entity {
                case .trip, .tripTitleVariant, .stay, .temporaryHome, .hexVisit, .yearWrapped: continue
                default: survivors[entity] = try oneRowPerID(drafts(entity), entity: entity)
                }
            }
            survivors[.stay] = try oneRowPerID(drafts(.stay), entity: .stay)
            survivors[.temporaryHome] = try temporaryHomes(drafts(.temporaryHome))
            try trips()
            survivors[.hexVisit] = try hexVisits(drafts(.hexVisit))
            survivors[.yearWrapped] = try yearWrapped(drafts(.yearWrapped))
            quarantine()
            try tabulate()
        }

        // Stage 1, value rules: rank each id's rows, keep the first.
        mutating func oneRowPerID(_ rows: [Draft], entity: BackupEntity) throws -> [Draft] {
            let dateKey: String? = switch entity {
            case .tripTitleVariant: "updatedAt"
            case .plannedTrip, .homeAreaOverride: "createdAt"
            default: nil
            }
            func rank(_ row: Draft) -> (Int, Double, Int64) {
                guard let dateKey else { return (0, 0, row.pk) }
                guard let date = row.date(dateKey), !date.isNaN else { return (1, 0, row.pk) }
                return (0, -date, row.pk)
            }
            var kept: [Draft] = []
            for (_, group) in try grouped(rows, entity: entity) {
                let ordered = group.sorted { rank($0) < rank($1) }
                kept.append(ordered[0])
                for loser in ordered.dropFirst() { archived(entity, loser, .duplicateUUID) }
            }
            return kept.sorted { $0.pk < $1.pk }
        }

        func grouped(_ rows: [Draft], entity: BackupEntity) throws -> [(UUID, [Draft])] {
            var groups: [UUID: [Draft]] = [:]
            var order: [UUID] = []
            for row in rows {
                guard let id = row.uuid("id") else { throw MigrationCheckError.malformedRow(entity: entity.rawValue, attribute: "id") }
                if groups[id] == nil { order.append(id) }
                groups[id, default: []].append(row)
            }
            return order.map { ($0, groups[$0]!) }
        }

        // Stage 1, TemporaryHome: removal wins; then main's twin rank; kept trips unioned.
        mutating func temporaryHomes(_ rows: [Draft]) throws -> [Draft] {
            func content(_ row: Draft) -> [String] {
                func text(_ key: String) -> String { row.string(key).map { "=" + $0 } ?? "" }
                func bits(_ key: String) -> String {
                    switch row.values[key] {
                    case .double(let bits)?, .date(let bits)?: String(bits)
                    default: ""
                    }
                }
                return [row.string("label") ?? "", bits("latitude"), bits("longitude"), bits("radiusKm"),
                        text("locality"), text("administrativeArea"), text("country"), text("isoCountryCode"),
                        bits("startedAt"), bits("endedAt"), text("timeZoneIdentifier"), bits("removedAt")]
            }
            func precedes(_ a: Draft, _ b: Draft) -> Bool {
                let (modifiedA, modifiedB) = (a.date("modifiedAt") ?? 0, b.date("modifiedAt") ?? 0)
                if modifiedA != modifiedB { return modifiedA > modifiedB }
                let (createdA, createdB) = (a.date("createdAt") ?? 0, b.date("createdAt") ?? 0)
                if createdA != createdB { return createdA < createdB }
                let (contentA, contentB) = (content(a), content(b))
                if contentA != contentB { return contentA.lexicographicallyPrecedes(contentB) }
                return a.pk < b.pk
            }
            var kept: [Draft] = []
            for (_, group) in try grouped(rows, entity: .temporaryHome) {
                let removed = group.filter { $0.values["removedAt"].map { $0 != .null } ?? false }
                var pool = removed.isEmpty ? group : removed
                // A full scan, not a sort: the rank need not be a strict order with NaN dates.
                var winner = pool.removeFirst()
                for row in pool where precedes(row, winner) { winner = row }
                var ids = Set<String>()
                for row in group {
                    for part in (row.string("keptTripIDs") ?? "").split(separator: ",") {
                        if let id = UUID(uuidString: part.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            ids.insert(id.uuidString)
                        }
                    }
                }
                winner.values["keptTripIDs"] = .string(ids.sorted().joined(separator: ","))
                kept.append(winner)
                for row in group where row.pk != winner.pk { archived(.temporaryHome, row, .duplicateUUID) }
            }
            return kept
        }

        // Stage 1 for Trip (main's twin collapse), the re-pointed children,
        // and stage 3's title selection.
        mutating func trips() throws {
            let stays = survivors[.stay] ?? []
            let tripRows = try drafts(.trip)
            let tripPKs = Set(tripRows.map(\.pk))
            var stayIndexesByTrip: [Int64: [Int]] = [:]
            for (index, stay) in stays.enumerated() {
                guard let parent = stay.parent else { continue }
                guard tripPKs.contains(parent.pk) else { throw MigrationCheckError.malformedRow(entity: "Stay", attribute: "trip") }
                stayIndexesByTrip[parent.pk, default: []].append(index)
            }
            let variants = try oneRowPerID(drafts(.tripTitleVariant), entity: .tripTitleVariant)
            var variantsByTrip: [Int64: [Draft]] = [:]
            for variant in variants {
                if let parent = variant.parent {
                    guard tripPKs.contains(parent.pk) else {
                        throw MigrationCheckError.malformedRow(entity: "TripTitleVariant", attribute: "trip")
                    }
                    variantsByTrip[parent.pk, default: []].append(variant)
                } else {
                    archived(.tripTitleVariant, variant, .unselectedTitleVariant)
                }
            }
            // Export order: newest start first (a NaN start last), then `_pk`.
            func startKey(_ row: Draft) -> Double {
                guard let start = row.date("startDate"), !start.isNaN else { return -.infinity }
                return start
            }
            let exportOrder = tripRows.sorted { a, b in
                startKey(a) != startKey(b) ? startKey(a) > startKey(b) : a.pk < b.pk
            }
            var offsets: [Int64: Int] = [:]
            for (offset, row) in exportOrder.enumerated() { offsets[row.pk] = offset }

            var stayRows = stays
            var keptTrips: [Draft] = []
            var keptVariants: [Draft] = []
            var unionSummary: LegacyV15Builder.UnionSummary?
            for (_, group) in try grouped(exportOrder, entity: .trip) {
                func stayIDs(_ trip: Draft) -> [UUID] {
                    (stayIndexesByTrip[trip.pk] ?? []).compactMap { stays[$0].uuid("id") }
                }
                let ranked = group.sorted { a, b in
                    let (countA, countB) = (stayIndexesByTrip[a.pk]?.count ?? 0, stayIndexesByTrip[b.pk]?.count ?? 0)
                    return countA != countB ? countA > countB : offsets[a.pk]! < offsets[b.pk]!
                }
                var trip = ranked[0]
                var hasWhole = true
                if group.count > 1 {
                    let union = Set(ranked.flatMap(stayIDs))
                    let whole = ranked.first { Set(stayIDs($0)) == union }
                    trip = whole ?? ranked[0]
                    hasWhole = whole != nil
                    if whole == nil {
                        try mergeWithoutWholeTwin(&trip, ranked: ranked, stayRows: &stayRows,
                                                  indexes: ranked.flatMap { stayIndexesByTrip[$0.pk] ?? [] },
                                                  summary: &unionSummary)
                    }
                    trip.values["customName"] = ranked.lazy.compactMap { $0.string("customName") }
                        .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        .map(Value.string) ?? .null
                    let edited = group.contains { $0.bool("userEdited") }
                    let ownEdit = group.contains { $0.bool("userEdited") && !$0.bool("keptByTemporaryHome") }
                    trip.values["userEdited"] = .bool(edited)
                    trip.values["keptByTemporaryHome"] = .bool(edited && !ownEdit)
                    for row in group where row.pk != trip.pk { archived(.trip, row, .duplicateUUID) }
                }
                keptTrips.append(trip)

                let groupVariants = ranked.flatMap { variantsByTrip[$0.pk] ?? [] }
                var chosen: [UUID: BackupLocalizedTitle] = [:]
                if hasWhole {
                    let titles = groupVariants.map { variant in
                        BackupLocalizedTitle(
                            id: variant.uuid("id") ?? UUID(), languageTag: variant.string("languageTag") ?? "",
                            title: variant.string("title") ?? "", sourceTitle: variant.string("sourceTitle") ?? "",
                            generationVersion: Int(variant.int("generationVersion") ?? 0),
                            updatedAt: Date(timeIntervalSinceReferenceDate: variant.date("updatedAt") ?? 0),
                            sourceRevision: variant.uuid("sourceRevision"))
                    }
                    for title in BackupLocalizedTitle.selected(
                        titles, canonicalTitle: trip.string("aiGeneratedTitle"), sourceRevision: trip.uuid("titleSourceRevision")) {
                        chosen[title.id] = title
                    }
                }
                for variant in groupVariants {
                    guard let id = variant.uuid("id"), let title = chosen[id] else {
                        archived(.tripTitleVariant, variant, .unselectedTitleVariant)
                        continue
                    }
                    var row = variant
                    // The selection normalizes the text it keeps.
                    row.values["languageTag"] = .string(title.languageTag)
                    row.values["title"] = .string(title.title)
                    row.values["sourceTitle"] = .string(title.sourceTitle)
                    keptVariants.append(row)
                }
            }
            survivors[.trip] = keptTrips
            survivors[.stay] = stayRows
            survivors[.tripTitleVariant] = keptVariants
        }

        /// Main's merge when no twin holds every stay: the union numbered in
        /// time order, dates spanning it, countries and provenance from it,
        /// its summary derived, the title prose dropped.
        mutating func mergeWithoutWholeTwin(
            _ trip: inout Draft, ranked: [Draft], stayRows: inout [Draft], indexes: [Int],
            summary: inout LegacyV15Builder.UnionSummary?
        ) throws {
            var seen = Set<UUID>()
            let union = indexes.filter { index in stayRows[index].uuid("id").map { seen.insert($0).inserted } ?? false }
                .sorted { a, b in
                    let (startA, startB) = (stayRows[a].date("startTime") ?? 0, stayRows[b].date("startTime") ?? 0)
                    if startA != startB { return startA < startB }
                    return (stayRows[a].uuid("id")?.uuidString ?? "") < (stayRows[b].uuid("id")?.uuidString ?? "")
                }
            for (order, index) in union.enumerated() { stayRows[index].values["orderInTrip"] = .int(Int64(order)) }
            func date(_ seconds: Double?) -> Date? { seconds.map { Date(timeIntervalSinceReferenceDate: $0) } }
            let parents = Set(indexes.compactMap { stayRows[$0].parent?.pk })
            let populated = ranked.filter { parents.contains($0.pk) }
            let starts = union.compactMap { date(stayRows[$0].date("startTime")) }
            let ends = union.compactMap { date(stayRows[$0].date("endTime")) }
            let start = (populated.compactMap { date($0.date("startDate")) } + [starts.min()].compactMap { $0 }).min()
            if let start { trip.values["startDate"] = .date(start) }
            if let end = date(trip.date("endDate")) {
                let latest = (populated.compactMap { date($0.date("endDate")) } + [end] + [ends.max()].compactMap { $0 }).max()
                trip.values["endDate"] = .date(latest ?? end)
            }
            let destination = StayCategory.destination.rawValue
            var codes: [String] = []
            for index in union where stayRows[index].string("categoryRaw") == destination {
                if let code = stayRows[index].string("isoCountryCode"), !codes.contains(code) { codes.append(code) }
            }
            trip.values["countryCodes"] = .string(codes.joined(separator: ","))
            let sources = Set(union.map { DataSource.decode(stayRows[$0].string("sourceRaw") ?? "") })
            trip.values["sourceRaw"] = .string(sources.count == 1 ? (sources.first ?? .liveSLC).rawValue : DataSource.merged.rawValue)
            for key in ["aiGeneratedTitle", "titleSourceRevision", "aiGeneratedSummary",
                        "summaryGeneratedAt", "summaryGenerationVersion", "summarySourceRaw"] {
                trip.values[key] = .null
            }
            // The derived summary: main's names against the Homes.
            if summary == nil {
                let homes = try (survivors[.home] ?? []).map {
                    try LegacyV15Builder.Rows.home(LegacyRowReader(.home, LegacyManifest.Row(pk: $0.pk, values: $0.values)))
                }
                let temporaryHomes = try (survivors[.temporaryHome] ?? []).map { row in
                    try LegacyV15Builder.Rows.temporaryHome(
                        LegacyRowReader(.temporaryHome, LegacyManifest.Row(pk: row.pk, values: row.values)), keptTripIDs: [])
                }
                let allStays = try stayRows.map {
                    try LegacyV15Builder.Rows.stay(LegacyRowReader(.stay, LegacyManifest.Row(pk: $0.pk, values: $0.values)))
                }
                summary = LegacyV15Builder.UnionSummary(homes: homes, temporaryHomes: temporaryHomes, stays: allStays)
            }
            var entry = try LegacyV15Builder.Rows.trip(LegacyRowReader(.trip, LegacyManifest.Row(pk: trip.pk, values: trip.values)))
            entry.stays = try union.map {
                try LegacyV15Builder.Rows.stay(LegacyRowReader(.stay, LegacyManifest.Row(pk: stayRows[$0].pk, values: stayRows[$0].values)))
            }
            trip.values["destinationSummary"] = .string(try summary!.destinationSummary(of: entry))
        }

        // Stage 2: one row per natural key, under its natural-key id.
        mutating func hexVisits(_ rows: [Draft]) throws -> [Draft] {
            var groups: [String: [Draft]] = [:]
            for row in rows {
                guard let h3 = row.string("h3Index") else { throw MigrationCheckError.malformedRow(entity: "HexVisit", attribute: "h3Index") }
                groups[h3, default: []].append(row)
            }
            var kept: [Draft] = []
            for (h3, group) in groups {
                func key(_ row: Draft) -> (String, Double, Double, Int64, Int64) {
                    (row.uuid("id")?.uuidString ?? "", row.date("firstVisited") ?? 0, row.date("lastVisited") ?? 0,
                     row.int("visitCount") ?? 0, row.pk)
                }
                let donors = group.sorted { key($0) < key($1) }
                var merged = donors[0]
                merged.values["id"] = .uuid(BackupNaturalKey.id(entity: .hexVisit, key: h3))
                for donor in donors.dropFirst() {
                    // `TripDataImporter.absorbHexVisit`, as Swift's min/max pick.
                    let (first, last) = (merged.date("firstVisited") ?? 0, merged.date("lastVisited") ?? 0)
                    let (donorFirst, donorLast) = (donor.date("firstVisited") ?? 0, donor.date("lastVisited") ?? 0)
                    if donorFirst < first { merged.values["firstVisited"] = donor.values["firstVisited"] }
                    if donorLast >= last { merged.values["lastVisited"] = donor.values["lastVisited"] }
                    if (donor.int("visitCount") ?? 0) >= (merged.int("visitCount") ?? 0) {
                        merged.values["visitCount"] = donor.values["visitCount"]
                    }
                    if merged.string("locality") == nil { merged.values["locality"] = donor.values["locality"] }
                    let (country, iso) = (merged.string("country"), merged.string("isoCountryCode"))
                    let (donorCountry, donorISO) = (donor.string("country"), donor.string("isoCountryCode"))
                    if country == nil, iso == nil {
                        merged.values["country"] = donor.values["country"]
                        merged.values["isoCountryCode"] = donor.values["isoCountryCode"]
                    } else if iso == nil, donorCountry == nil || donorCountry == country {
                        merged.values["isoCountryCode"] = donor.values["isoCountryCode"]
                    } else if country == nil, donorISO == nil || donorISO == iso {
                        merged.values["country"] = donor.values["country"]
                    }
                }
                kept.append(merged)
                if group.count > 1 { for row in group { archived(.hexVisit, row, .naturalKeyMerge) } }
            }
            return kept
        }

        mutating func yearWrapped(_ rows: [Draft]) throws -> [Draft] {
            var groups: [Int64: [Draft]] = [:]
            for row in rows {
                guard let year = row.int("year") else { throw MigrationCheckError.malformedRow(entity: "YearWrapped", attribute: "year") }
                groups[year, default: []].append(row)
            }
            var kept: [Draft] = []
            for (year, group) in groups {
                // The newest generation (generatedAt, then id) carries the content.
                var donor = group[0]
                for row in group.dropFirst() {
                    let (a, b) = (row.date("generatedAt") ?? 0, donor.date("generatedAt") ?? 0)
                    let newer = a != b ? a > b : (row.uuid("id")?.uuidString ?? "") > (donor.uuid("id")?.uuidString ?? "")
                    if newer { donor = row }
                }
                var merged = donor
                merged.values["id"] = .uuid(BackupNaturalKey.id(entity: .yearWrapped, key: String(year)))
                let viewed = group.compactMap { $0.date("viewedAt") }.map { Date(timeIntervalSinceReferenceDate: $0) }.min()
                merged.values["viewedAt"] = viewed.map(Value.date) ?? .null
                kept.append(merged)
                if group.count > 1 { for row in group { archived(.yearWrapped, row, .naturalKeyMerge) } }
            }
            return kept
        }

        // The importer's quarantine: a row holding NaN in a Double or Date is
        // archived; a trip's stays and titles go with it.
        mutating func quarantine() {
            func hasNaN(_ row: Draft) -> Bool {
                row.values.values.contains { value in
                    switch value {
                    case .double(let bits), .date(let bits): Double(bitPattern: bits).isNaN
                    default: false
                    }
                }
            }
            var lostTrips = Set<UUID>()
            survivors[.trip] = (survivors[.trip] ?? []).filter { trip in
                guard hasNaN(trip), let id = trip.uuid("id") else { return true }
                quarantined(.trip, id: id, .unstorableValue)
                lostTrips.insert(id)
                return false
            }
            for entity in BackupEntity.allCases where entity != .trip {
                survivors[entity] = (survivors[entity] ?? []).filter { row in
                    guard let id = row.uuid("id") else { return true }
                    if [.stay, .tripTitleVariant].contains(entity), let parent = row.parent?.id, lostTrips.contains(parent) {
                        quarantined(entity, id: id, .parentUnstorable)
                        return false
                    }
                    guard hasNaN(row) else { return true }
                    quarantined(entity, id: id, .unstorableValue)
                    return false
                }
            }
        }

        // Staging terms: columns, SQL values, identities.
        mutating func tabulate() throws {
            for entity in BackupEntity.allCases {
                guard let manifest = post.entity(entity) else { continue }
                let attributes = manifest.attributes.map(\.name)
                let relationships = manifest.relationships.filter { !$0.isToMany }.map(\.name)
                let columns = attributes.map(BackupEntity.stagingColumn(forAttribute:))
                    + relationships.map(BackupEntity.stagingColumn(forRelationship:))
                let identityAttribute = switch entity {
                case .hexVisit: "h3Index"
                case .yearWrapped: "year"
                default: "id"
                }
                var table = Table(
                    entity: entity, columns: columns,
                    identityColumn: BackupEntity.stagingColumn(forAttribute: identityAttribute))
                for row in survivors[entity] ?? [] {
                    var values = attributes.map { MigrationExpectation.sqlValue(row.values[$0] ?? .null) }
                    for relationship in relationships {
                        if case .reference(_, let id)? = row.values[relationship], let id {
                            values.append(id.sqlValue)
                        } else {
                            values.append(.null)
                        }
                    }
                    table.rows[MigrationExpectation.sqlValue(row.values[identityAttribute] ?? .null)] = values
                }
                try post.forEachRow(of: entity) { row in
                    table.postRows.append((row.pk, MigrationExpectation.sqlValue(row.values[identityAttribute] ?? .null)))
                }
                expectation.tables[entity] = table
            }
        }
    }

    /// A manifest value as staging stores it. SQLite keeps a REAL with no
    /// fraction as an integer on disk and reads it back positive, so -0
    /// reads as 0: the one change the store itself makes to a value.
    static func sqlValue(_ value: Value) -> SQLValue {
        switch value {
        case .null: .null
        case .bool(let v): .integer(v ? 1 : 0)
        case .int(let v): .integer(v)
        case .double(let bits), .date(let bits):
            .real(Double(bitPattern: bits) == 0 ? 0 : Double(bitPattern: bits))
        case .string(let v): .text(v)
        case .uuid(let v): v.sqlValue
        case .data(let v): .blob(v)
        case .reference(_, let id): id?.sqlValue ?? .null
        }
    }
}
