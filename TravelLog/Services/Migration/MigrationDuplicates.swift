//
//  MigrationDuplicates.swift
//  TravelLog
//
//  Stages 1 and 2 of the v15 build (plan 1.5): the released store can hold
//  one UUID on several rows of a table (two devices, CloudKit twins), and
//  several rows for one natural key (an H3 cell, a Wrapped year). The new
//  store holds neither, so before main's exporter mapping runs:
//
//  1. Global UUID resolution, per entity, across the whole store: exactly
//     one row per id survives; every other row goes to the archive in full.
//  2. Natural keys: HexVisit rows merge per `h3Index`, YearWrapped rows per
//     `year`, by the importer's own merge, under their natural-key ids.
//
//  Pure. Ships in the migration release only.
//

import Foundation

// MARK: - Archive

/// Why a post-manifest row is not in staging as it stood.
nonisolated enum MigrationArchiveReason: String, Codable, Sendable, CaseIterable {
    /// Stage 1: lost its entity's UUID resolution.
    case duplicateUUID
    /// Stage 2: one of several rows of a natural key, merged into one.
    case naturalKeyMerge
    /// Stage 3: a title variant `BackupLocalizedTitle.selected` did not pick.
    case unselectedTitleVariant
    /// The importer: the row holds NaN (`MigrationArchiveEntry.Reason`).
    case unstorableValue
    /// The importer: a stay or title of a trip archived for NaN.
    case parentUnstorable
}

/// One archived post-manifest row, written by the builder.
nonisolated struct MigrationArchiveRecord: Sendable, Equatable {
    var entity: BackupEntity
    var pk: Int64
    var id: UUID?
    var reason: MigrationArchiveReason
    /// The row of the same id or natural key that survived, if any.
    var winnerPK: Int64?
    /// The post-manifest row in full.
    var row: [String: LegacyStoreGateway.Value]

    init(entity: BackupEntity, row: LegacyManifest.Row, reason: MigrationArchiveReason, winnerPK: Int64?) {
        self.entity = entity
        pk = row.pk
        if case .uuid(let id)? = row.values["id"] { self.id = id } else { id = nil }
        self.reason = reason
        self.winnerPK = winnerPK
        self.row = row.values
    }

    private struct Line: Encodable {
        let pk: Int64
        let entity: String
        let id: String?
        let reason: String
        let row: [String: LegacyStoreGateway.Value]
        let winnerPK: Int64?

        enum CodingKeys: String, CodingKey { case pk = "_pk", entity, id, reason, row, winnerPK }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(pk, forKey: .pk)
            try container.encode(entity, forKey: .entity)
            try container.encode(id, forKey: .id)
            try container.encode(reason, forKey: .reason)
            try container.encode(row, forKey: .row)
            try container.encode(winnerPK, forKey: .winnerPK)
        }
    }

    /// `{"_pk","entity","id","reason","row","winnerPK"}`, keys sorted, no newline.
    func jsonLine() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Line(
            pk: pk, entity: entity.rawValue, id: id?.uuidString, reason: reason.rawValue,
            row: row, winnerPK: winnerPK))
    }
}

/// One line of `archive.ndjson` as read back: the builder's lines carry the
/// post-manifest `_pk`, the importer's (`MigrationArchiveEntry`) the id.
nonisolated struct MigrationArchiveLine: Decodable, Sendable, Hashable {
    var entity: String
    var pk: Int64?
    var id: UUID?
    var reason: String
    /// A builder line's payload: the post-manifest row (nil on importer lines).
    var row: [String: LegacyStoreGateway.Value]?

    enum CodingKeys: String, CodingKey { case entity, pk = "_pk", id, reason, row }

    init(entity: String, pk: Int64?, id: UUID?, reason: String, row: [String: LegacyStoreGateway.Value]? = nil) {
        (self.entity, self.pk, self.id, self.reason, self.row) = (entity, pk, id, reason, row)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entity = try container.decode(String.self, forKey: .entity)
        pk = try container.decodeIfPresent(Int64.self, forKey: .pk)
        id = try container.decodeIfPresent(UUID.self, forKey: .id)
        reason = try container.decode(String.self, forKey: .reason)
        // Only the builder's lines carry a manifest row; the importer's
        // `row` is its own backup entry.
        row = pk == nil ? nil : try container.decodeIfPresent([String: LegacyStoreGateway.Value].self, forKey: .row)
    }
}

/// `runs/<id>/archive.ndjson`: the builder's records, then the importer's.
nonisolated enum MigrationArchiveFile {
    static let fileName = "archive.ndjson"

    /// Replaces `url` atomically: a hidden partial sibling, fsynced, renamed.
    static func write(
        _ builder: [MigrationArchiveRecord], importer: [MigrationArchiveEntry], to url: URL
    ) throws(MigrationCheckError) {
        do {
            var data = Data()
            for record in builder {
                data.append(try record.jsonLine())
                data.append(UInt8(ascii: "\n"))
            }
            for entry in importer {
                data.append(try entry.jsonLine())
                data.append(UInt8(ascii: "\n"))
            }
            try MigrationFiles.replace(url) { partial in
                guard FileManager.default.createFile(
                    atPath: partial.path, contents: data,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        } catch {
            throw MigrationCheckError(error)
        }
    }

    static func read(at url: URL) throws(MigrationCheckError) -> [MigrationArchiveLine] {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw MigrationCheckError(error) }
        let decoder = JSONDecoder()
        var lines: [MigrationArchiveLine] = []
        for slice in data.split(separator: UInt8(ascii: "\n")) where !slice.isEmpty {
            do { lines.append(try decoder.decode(MigrationArchiveLine.self, from: Data(slice))) } catch {
                throw .malformedRow(entity: "archive", attribute: "line")
            }
        }
        return lines
    }
}

/// Writes outputs under a hidden temporary name, fsyncs them and renames
/// them into place, so a reader sees a whole file or none.
nonisolated enum MigrationFiles {
    /// The temporary names the migration's whole-file writes use, which a
    /// killed write leaves behind: `.<name>.partial-<UUID>` (this type,
    /// LegacyStoreKit's manifest and evidence writers), `.<name>.tmp-<UUID>`
    /// (`DurableFile`) and `<name>.sb-<hex>-<suffix>` (Foundation's atomic
    /// `Data.write`). Never the name of a file a run keeps.
    static func isTemporaryName(_ name: String) -> Bool {
        if name.hasPrefix(".") {
            for marker in [".partial-", ".tmp-"] {
                guard let range = name.range(of: marker, options: .backwards), range.lowerBound > name.index(after: name.startIndex)
                else { continue }
                if UUID(uuidString: String(name[range.upperBound...])) != nil { return true }
            }
        }
        return isAtomicWriteName(name)
    }

    /// `<name>.sb-<hex>-<suffix>`: Foundation's temporary name for an
    /// atomic `Data.write` beside its file.
    static func isAtomicWriteName(_ name: String, of file: String? = nil) -> Bool {
        guard let range = name.range(of: ".sb-", options: .backwards), range.lowerBound > name.startIndex else { return false }
        if let file, name[..<range.lowerBound] != file { return false }
        let parts = name[range.upperBound...].split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return parts[0].allSatisfy(\.isHexDigit) && parts[1].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func replace(_ url: URL, write: (URL) throws -> Void) throws {
        let directory = url.deletingLastPathComponent()
        let partial = directory.appendingPathComponent(".\(url.lastPathComponent).partial-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: partial) }
        try write(partial)
        let handle = try FileHandle(forUpdating: partial)
        defer { try? handle.close() }
        guard fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0 || fsync(handle.fileDescriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard rename(partial.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let directoryDescriptor = open(directory.path, O_RDONLY)
        if directoryDescriptor >= 0 {
            _ = fsync(directoryDescriptor)
            close(directoryDescriptor)
        }
    }
}

// MARK: - Stage 1

nonisolated enum MigrationDuplicates {
    typealias Row = LegacyManifest.Row

    /// The stage-1 winner rule of an entity resolved by row values alone.
    enum Rule: Equatable, Sendable {
        /// The lowest `_pk` (field-identical rows collapse losslessly).
        case lowestPK
        /// The greatest date in the attribute, then the lowest `_pk`.
        case latest(String)
    }

    /// Nil for Trip and TemporaryHome (their twin rules need more than one
    /// row's values) and for HexVisit and YearWrapped (natural keys).
    static func rule(for entity: BackupEntity) -> Rule? {
        switch entity {
        case .trip, .temporaryHome, .hexVisit, .yearWrapped: nil
        case .tripTitleVariant: .latest("updatedAt")
        case .plannedTrip, .homeAreaOverride: .latest("createdAt")
        case .stay, .locationPing, .visit, .hiddenPhoto, .pinnedPhoto, .photoImportState, .routinePlace, .home:
            .lowestPK
        }
    }

    struct Resolution: Sendable {
        /// One row per id, ascending `_pk`.
        var winners: [Row] = []
        var archived: [MigrationArchiveRecord] = []
    }

    /// Stage 1 for an entity with a `rule(for:)`: one row per `id`.
    static func resolveUUIDs(_ rows: [Row], entity: BackupEntity) throws(MigrationCheckError) -> Resolution {
        guard let rule = rule(for: entity) else { preconditionFailure("\(entity) has its own stage-1 rule") }
        var groups: [UUID: [Row]] = [:]
        var order: [UUID] = []
        for row in rows {
            let id = try LegacyRowReader(entity, row).uuid("id")
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(row)
        }
        var resolution = Resolution()
        for id in order {
            let group = groups[id]!
            guard group.count > 1 else { resolution.winners.append(group[0]); continue }
            var winner = group[0]
            for row in group.dropFirst() {
                if try outranks(row, winner, rule: rule, entity: entity) { winner = row }
            }
            resolution.winners.append(winner)
            for row in group where row.pk != winner.pk {
                resolution.archived.append(MigrationArchiveRecord(
                    entity: entity, row: row, reason: .duplicateUUID, winnerPK: winner.pk))
            }
        }
        resolution.winners.sort { $0.pk < $1.pk }
        return resolution
    }

    private static func outranks(_ a: Row, _ b: Row, rule: Rule, entity: BackupEntity) throws(MigrationCheckError) -> Bool {
        if case .latest(let attribute) = rule {
            let (dateA, dateB) = (
                try LegacyRowReader(entity, a).date(attribute).timeIntervalSinceReferenceDate,
                try LegacyRowReader(entity, b).date(attribute).timeIntervalSinceReferenceDate)
            // A NaN date ranks below every date.
            switch (dateA.isNaN, dateB.isNaN) {
            case (false, true): return true
            case (true, false): return false
            case (false, false) where dateA != dateB: return dateA > dateB
            default: break
            }
        }
        return a.pk < b.pk
    }

    // MARK: TemporaryHome

    /// Main's `HomeAnchors` twin rule on rows: an id with any removed row is
    /// a removed declaration (its winner ranked among the removed rows);
    /// otherwise the winner is the latest `modifiedAt`, then the earliest
    /// `createdAt`, then the smallest stored content, then the lowest `_pk`.
    /// The winner carries the kept trips of every row of its id
    /// (`TemporaryHome.keptTripIDs(of:)`).
    struct TemporaryHomeWinner: Sendable {
        var row: Row
        var keptTripIDs: Set<UUID>
    }

    static func resolveTemporaryHomes(
        _ rows: [Row]
    ) throws(MigrationCheckError) -> (winners: [TemporaryHomeWinner], archived: [MigrationArchiveRecord]) {
        var groups: [UUID: [Row]] = [:]
        var order: [UUID] = []
        for row in rows {
            let id = try LegacyRowReader(.temporaryHome, row).uuid("id")
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(row)
        }
        var winners: [TemporaryHomeWinner] = []
        var archived: [MigrationArchiveRecord] = []
        for id in order {
            let group = groups[id]!
            var kept = Set<UUID>()
            for row in group { kept.formUnion(keptTripIDSet(try LegacyRowReader(.temporaryHome, row).string("keptTripIDs"))) }
            var removed: [Row] = []
            for row in group {
                if try LegacyRowReader(.temporaryHome, row).dateOrNil("removedAt") != nil { removed.append(row) }
            }
            let candidates = removed.isEmpty ? group : removed
            var winner = candidates[0]
            for row in candidates.dropFirst() {
                if try temporaryHomeOutranks(row, winner) { winner = row }
            }
            winners.append(TemporaryHomeWinner(row: winner, keptTripIDs: kept))
            for row in group where row.pk != winner.pk {
                archived.append(MigrationArchiveRecord(
                    entity: .temporaryHome, row: row, reason: .duplicateUUID, winnerPK: winner.pk))
            }
        }
        winners.sort { $0.row.pk < $1.row.pk }
        return (winners, archived)
    }

    /// `TemporaryHome.keptTripIDSet`: comma-separated UUIDs, junk ignored.
    static func keptTripIDSet(_ stored: String) -> Set<UUID> {
        Set(stored.split(separator: ",").compactMap {
            UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines))
        })
    }

    private static func temporaryHomeOutranks(_ a: Row, _ b: Row) throws(MigrationCheckError) -> Bool {
        let (ra, rb) = (LegacyRowReader(.temporaryHome, a), LegacyRowReader(.temporaryHome, b))
        let (modifiedA, modifiedB) = (try ra.date("modifiedAt"), try rb.date("modifiedAt"))
        if modifiedA != modifiedB { return modifiedA > modifiedB }
        let (createdA, createdB) = (try ra.date("createdAt"), try rb.date("createdAt"))
        if createdA != createdB { return createdA < createdB }
        let (contentA, contentB) = (try storedContent(ra), try storedContent(rb))
        if contentA != contentB { return contentA.lexicographicallyPrecedes(contentB) }
        return a.pk < b.pk
    }

    /// Main's `HomeAnchors.storedContent`: every field the date ranks do not
    /// cover, in a fixed order; nil and empty stay distinct.
    private static func storedContent(_ row: LegacyRowReader) throws(MigrationCheckError) -> [String] {
        func text(_ value: String?) -> String { value.map { "=" + $0 } ?? "" }
        func date(_ value: Date?) -> String {
            value.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? ""
        }
        return [
            try row.string("label"),
            String(try row.double("latitude").bitPattern), String(try row.double("longitude").bitPattern),
            String(try row.double("radiusKm").bitPattern),
            text(try row.stringOrNil("locality")), text(try row.stringOrNil("administrativeArea")),
            text(try row.stringOrNil("country")), text(try row.stringOrNil("isoCountryCode")),
            date(try row.date("startedAt")), date(try row.dateOrNil("endedAt")),
            text(try row.stringOrNil("timeZoneIdentifier")), date(try row.dateOrNil("removedAt")),
        ]
    }

    // MARK: Trip

    /// One physical trip row as main's exporter snapshots it: its own
    /// (stage-1 winning) stays and title variants.
    struct TripCandidate: Sendable {
        var pk: Int64
        var snapshot: ExportTripSnapshot
        /// The row's title variants, unselected.
        var variants: [BackupLocalizedTitle]
    }

    struct CollapsedTrip: Sendable {
        var snapshot: ExportTripSnapshot
        /// The row the entry stands for: the whole twin, else the first ranked.
        var winnerPK: Int64
        /// Every row of the id, ranked (the winner among them).
        var pks: [Int64]
        /// Whether a twin held the whole union (it then keeps its title prose).
        var hasWholeTwin: Bool
        /// Every title variant of every row of the id.
        var variants: [BackupLocalizedTitle]
    }

    /// Main's `TripDataExporter.collapsingUUIDTwins` (7b10e9e) on rows in
    /// export order (newest first): UUID twins leave as one entry at the
    /// first twin's position, with the stays of every twin (each stay UUID
    /// once), the OR of their edit marks and the first non-empty name (the
    /// twin with the most stays first, then export order). A twin holding
    /// the whole union keeps its stays, dates and title prose; otherwise the
    /// union is renumbered in time order, its dates, countries and provenance
    /// come from the stays, its destination summary from `unionSummary`, and
    /// its prose is dropped. Single rows pass through.
    static func collapsingTripTwins(
        _ candidates: [TripCandidate],
        unionSummary: (ExportTripSnapshot) throws -> String
    ) rethrows -> [CollapsedTrip] {
        var twinsByID: [UUID: [(offset: Int, candidate: TripCandidate)]] = [:]
        for (offset, candidate) in candidates.enumerated() {
            twinsByID[candidate.snapshot.id, default: []].append((offset, candidate))
        }
        var emitted = Set<UUID>()
        var collapsed: [CollapsedTrip] = []
        for candidate in candidates where emitted.insert(candidate.snapshot.id).inserted {
            let twins = twinsByID[candidate.snapshot.id] ?? []
            guard twins.count > 1 else {
                collapsed.append(CollapsedTrip(
                    snapshot: candidate.snapshot, winnerPK: candidate.pk, pks: [candidate.pk],
                    hasWholeTwin: true, variants: candidate.variants))
                continue
            }
            collapsed.append(try mergedTwins(twins, unionSummary: unionSummary))
        }
        return collapsed
    }

    private static func mergedTwins(
        _ twins: [(offset: Int, candidate: TripCandidate)],
        unionSummary: (ExportTripSnapshot) throws -> String
    ) rethrows -> CollapsedTrip {
        // The twin with the most stays first; equal counts keep the export order.
        let ranked = twins.sorted { a, b in
            a.candidate.snapshot.stays.count != b.candidate.snapshot.stays.count
                ? a.candidate.snapshot.stays.count > b.candidate.snapshot.stays.count : a.offset < b.offset
        }.map(\.candidate)
        var seenStayIDs = Set<UUID>()
        var union: [ExportStaySnapshot] = []
        for twin in ranked {
            for stay in twin.snapshot.stays where seenStayIDs.insert(stay.id).inserted { union.append(stay) }
        }
        let whole = ranked.first { Set($0.snapshot.stays.map(\.id)) == seenStayIDs }
        let winner = whole ?? ranked[0]
        var merged = winner.snapshot
        if whole == nil {
            merged.stays = union.sorted {
                ($0.startTime, $0.id.uuidString) < ($1.startTime, $1.id.uuidString)
            }
            for index in merged.stays.indices { merged.stays[index].orderInTrip = index }
            let populated = ranked.map(\.snapshot).filter { !$0.stays.isEmpty }
            let firstStart = merged.stays.map(\.startTime).min()
            let lastEnd = merged.stays.map(\.endTime).max()
            merged.startDate = (populated.map(\.startDate) + [firstStart].compactMap { $0 })
                .min() ?? merged.startDate
            merged.endDate = merged.endDate.map { end in
                (populated.compactMap(\.endDate) + [end, lastEnd].compactMap { $0 }).max() ?? end
            }
            var seenCodes = Set<String>()
            merged.countryCodes = merged.stays
                .filter { $0.categoryRaw == StayCategory.destination.rawValue }
                .compactMap(\.isoCountryCode)
                .filter { seenCodes.insert($0).inserted }
                .joined(separator: ",")
            let sources = Set(merged.stays.map { DataSource.decode($0.sourceRaw) })
            merged.sourceRaw = sources.count == 1
                ? (sources.first ?? .liveSLC).rawValue : DataSource.merged.rawValue
            merged.destinationSummary = ""
            merged.destinationSummary = try unionSummary(merged)
            merged.aiGeneratedTitle = nil
            merged.titleSourceRevision = nil
            merged.aiGeneratedSummary = nil
            merged.summaryGeneratedAt = nil
            merged.summaryGenerationVersion = nil
            merged.summarySourceRaw = nil
            merged.localizedTitles = []
        }
        let snapshots = twins.map(\.candidate.snapshot)
        let userEdited = snapshots.contains { $0.userEdited }
        let userOwned = snapshots.contains { $0.userEdited && !$0.keptByTemporaryHome }
        merged.customName = ranked.lazy.compactMap(\.snapshot.customName)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        merged.userEdited = userEdited
        merged.keptByTemporaryHome = userEdited && !userOwned
        return CollapsedTrip(
            snapshot: merged, winnerPK: winner.pk, pks: ranked.map(\.pk),
            hasWholeTwin: whole != nil, variants: ranked.flatMap(\.variants))
    }

    // MARK: - Stage 2

    struct NaturalKeyResolution<Snapshot: Sendable>: Sendable {
        /// One entry per key, under its natural-key id, in key order.
        var entries: [Snapshot] = []
        var archived: [MigrationArchiveRecord] = []
    }

    /// HexVisit rows merged per `h3Index` by the importer's own plan
    /// (`TripDataImporter.hexVisitRestorePlan` into an empty store): the
    /// group's first row in its donor order absorbs the rest, under
    /// `BackupNaturalKey.id`. Every row of a merged group is archived.
    static func mergeHexVisits(
        _ rows: [(pk: Int64, row: Row, snapshot: ExportHexVisitSnapshot)]
    ) -> NaturalKeyResolution<ExportHexVisitSnapshot> {
        var result = NaturalKeyResolution<ExportHexVisitSnapshot>()
        let plan = TripDataImporter.hexVisitRestorePlan(rows.map(\.snapshot), stored: [])
        result.entries = plan.newRows
        let groups = Dictionary(grouping: rows, by: \.snapshot.h3Index)
        for h3 in groups.keys.sorted() {
            let group = groups[h3]!
            guard group.count > 1 else { continue }
            // The plan's donor order; the row's pk breaks a full tie.
            let first = group.min { a, b in
                let (x, y) = (a.snapshot, b.snapshot)
                if (x.id.uuidString, x.firstVisited, x.lastVisited, x.visitCount)
                    != (y.id.uuidString, y.firstVisited, y.lastVisited, y.visitCount) {
                    return (x.id.uuidString, x.firstVisited, x.lastVisited, x.visitCount)
                        < (y.id.uuidString, y.firstVisited, y.lastVisited, y.visitCount)
                }
                return a.pk < b.pk
            }!
            for member in group.sorted(by: { $0.pk < $1.pk }) {
                result.archived.append(MigrationArchiveRecord(
                    entity: .hexVisit, row: member.row, reason: .naturalKeyMerge, winnerPK: first.pk))
            }
        }
        return result
    }

    /// YearWrapped rows merged per `year` by the importer's own plan
    /// (`yearWrappedRestorePlan` into an empty store): the newest
    /// generation's content, the earliest `viewedAt`, under
    /// `BackupNaturalKey.id`. Every row of a merged year is archived.
    static func mergeYearWrapped(
        _ rows: [(pk: Int64, row: Row, snapshot: ExportYearWrappedSnapshot)]
    ) -> NaturalKeyResolution<ExportYearWrappedSnapshot> {
        var result = NaturalKeyResolution<ExportYearWrappedSnapshot>()
        let plan = TripDataImporter.yearWrappedRestorePlan(rows.map(\.snapshot), stored: [])
        result.entries = plan.newRows
        let groups = Dictionary(grouping: rows, by: \.snapshot.year)
        for year in groups.keys.sorted() {
            let group = groups[year]!
            guard group.count > 1 else { continue }
            let donor = group.max { a, b in
                let (x, y) = (a.snapshot, b.snapshot)
                if x.generatedAt != y.generatedAt { return x.generatedAt < y.generatedAt }
                if x.id != y.id { return x.id.uuidString < y.id.uuidString }
                return a.pk > b.pk
            }!
            for member in group.sorted(by: { $0.pk < $1.pk }) {
                result.archived.append(MigrationArchiveRecord(
                    entity: .yearWrapped, row: member.row, reason: .naturalKeyMerge, winnerPK: donor.pk))
            }
        }
        return result
    }
}
