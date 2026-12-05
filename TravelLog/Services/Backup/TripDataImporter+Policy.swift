//
//  TripDataImporter+Policy.swift
//  TravelLog
//
//  The importer's two policies.
//
//  `.userRestore` is the restore Settings runs: a backup that may be old,
//  hand-edited or damaged merges into a live store, and every entry is held
//  to what the live app writes (`TripDataImporter+Admission`), re-derived
//  where the app derives it, or counted and skipped.
//
//  `.migration` is the strict import the legacy-store migration runs into its
//  private, empty staging store. The v15 document comes from the migration's
//  own builder, which has already resolved duplicate ids, natural keys and
//  title selection, so every entry lands exactly as the document holds it:
//
//    - An entry that does not decode, or that the user restore would skip,
//      throws `StrictImportError.strictViolation(section:index:reason:)`. The
//      error names where, never what.
//    - Nothing is clamped, refused for its size or re-derived: no admission,
//      no airport stamp, no cell re-indexing, no summary or title derivation,
//      no title selection, no empty-trip guard, no Home collapse.
//    - A row holding a value SQLite cannot store (NaN, which it reads as NULL)
//      is not written: it goes to the archive (`MigrationArchiveEntry`) with
//      reason `unstorableValue`, and a trip's stays and titles with it.
//      Infinity is a REAL SQLite stores, so it lands as it is.
//    - No side effect reaches this device's state: the defaults, key-value
//      store and files already hold its values. What a user restore would
//      have written there is recorded in `MigrationSideEffects` instead.
//    - No `PipelineGate` (staging is a separate database) and no `AppDelegate`
//      state. Every row is stamped `StoreChangeRecord.migrated`.
//
//  A strict import that throws leaves the staging store partly written; the
//  migration discards it and starts a new run.
//

import Foundation
import os.log

/// How `TripDataImporter` treats a backup (`TripDataImporter(modelContainer:policy:)`,
/// `TripDataImporter.parse(_:policy:)`).
nonisolated enum ImportPolicy: String, Sendable, CaseIterable {
    /// The user's restore from a backup file: today's behaviour.
    case userRestore
    /// The legacy-store migration's strict import into its staging store.
    case migration

    /// What each policy does where a user restore skips an entry for
    /// `reason`. A user restore skips and counts it; the strict import never
    /// skips: the entry either lands as stored or fails the import. The
    /// switch is exhaustive, so a new reason cannot go unclassified.
    func handling(of reason: RestoreSkipReason) -> SkipHandling {
        guard self == .migration else { return .skipped }
        switch reason {
        // The staging store starts empty: anything already there is a failure.
        case .alreadyStored, .storeHoldsImportState: return .violation
        // The builder resolves every duplicate id first.
        case .duplicateInFile, .removedInFile: return .violation
        // The builder writes no entry that fails to decode, and no removed
        // temporary home without its removal date.
        case .malformed, .noRemovalDate: return .violation
        // The cell string is stored as it is, never derived again.
        case .invalidCoordinates: return .landsVerbatim
        // Every trip lands, with every stay and title it holds, including a
        // trip with no stays.
        case .parentNotRestored, .emptyTrip, .notTitleWinner, .titleNotRestored: return .landsVerbatim
        // The kind's raw value is stored as it is.
        case .unknownKind: return .landsVerbatim
        // A photo choice lands whether or not its trip exists, and twice for
        // one photo if the store held it twice.
        case .noTrip, .choiceHeld: return .landsVerbatim
        }
    }

    nonisolated enum SkipHandling: String, Sendable {
        /// The entry is counted and left out (user restore only).
        case skipped
        /// The strict import writes the entry as stored instead.
        case landsVerbatim
        /// The strict import throws `StrictImportError.strictViolation`.
        case violation
    }
}

/// Why a strict import stopped. No case carries a value from the backup.
nonisolated enum StrictImportError: Error, Sendable, Equatable, CustomStringConvertible {
    /// `section` is the document member (`trips`, `trips[3].stays`, `pings`,
    /// or `store`/`payload` for the preconditions), `index` the entry's
    /// position in it.
    case strictViolation(section: String, index: Int, reason: StrictViolationReason)

    var description: String {
        switch self {
        case let .strictViolation(section, index, reason):
            "strict import violation: \(section)[\(index)] \(reason.code)"
        }
    }
}

nonisolated enum StrictViolationReason: Sendable, Equatable {
    /// The entry does not decode as the record it stands for.
    case undecodable
    /// An entry a user restore would skip (`ImportPolicy.handling(of:)`).
    case skip(RestoreSkipReason)
    /// A live temporary-home entry that carries a removal date.
    case removalOnLiveEntry
    /// A hex cell or Wrapped year repeated in the document.
    case repeatedNaturalKey
    /// A hex cell or Wrapped year whose id is not its natural key's.
    case naturalKeyMismatch
    /// The staging store already holds rows.
    case storeNotEmpty
    /// The payload was parsed under `.userRestore`, which drops what it cannot admit.
    case lenientPayload
    /// The importer was made with `.userRestore`.
    case wrongPolicy
    /// A root member named twice: the scanner keeps the last, so the earlier
    /// value would vanish without an account.
    case repeatedMember

    /// A stable name for logs and the migration receipt.
    var code: String {
        switch self {
        case .undecodable: "undecodable"
        case .skip(let reason): "skip.\(reason.rawValue)"
        case .removalOnLiveEntry: "removalOnLiveEntry"
        case .repeatedNaturalKey: "repeatedNaturalKey"
        case .naturalKeyMismatch: "naturalKeyMismatch"
        case .storeNotEmpty: "storeNotEmpty"
        case .lenientPayload: "lenientPayload"
        case .wrongPolicy: "wrongPolicy"
        case .repeatedMember: "repeatedMember"
        }
    }
}

/// One row the strict import did not write, for the migration's
/// `archive.ndjson`.
nonisolated struct MigrationArchiveEntry: Sendable, Equatable {
    nonisolated enum Reason: String, Sendable {
        /// The row holds a value SQLite cannot store (NaN), named in `fields`.
        case unstorableValue
        /// A stay or title of a trip archived for `unstorableValue`.
        case parentUnstorable
    }

    let entity: BackupEntity
    let id: UUID
    let reason: Reason
    /// The attributes holding the unstorable value (empty for `parentUnstorable`).
    let fields: [String]
    /// The row as the backup document carries it (a trip without its stays
    /// and titles, which have entries of their own). NaN is written "NaN".
    let row: Data

    /// One NDJSON line: `{"entity", "fields", "id", "reason", "row"}`, the
    /// row as a JSON object. No trailing newline.
    func jsonLine() throws -> Data {
        let object: [String: Any] = [
            "entity": entity.rawValue,
            "id": id.uuidString,
            "reason": reason.rawValue,
            "fields": fields,
            "row": try JSONSerialization.jsonObject(with: row),
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

/// What a user restore of the same payload would have written to this
/// device's side state, which the strict import withheld. Recorded, never
/// performed: the migration's device already holds these values.
nonisolated struct MigrationSideEffects: Sendable, Equatable {
    nonisolated enum Effect: String, Sendable, CaseIterable {
        /// The Home collapse's alias log (`PlacesDeduplicator.homeAliasesKey`).
        case homeAliases
        /// Temporary-home reconciliations (`CoverageReconciliationQueue`).
        case coverageReconciliation
        /// The Removed Trips queue (`DissolvedTripQueue.restore`).
        case removedTripsQueue
        /// The offline-geocoder backfill, Visit relink and title-refresh latches.
        case latchClears
        /// The active-Home title fingerprint.
        case titleFingerprint
        /// Generated-title invalidation after a Home change.
        case generatedTitleInvalidation
        /// Favorites the caller would merge.
        case favourites
        /// Earlier Travels the caller would merge.
        case rememberedCountries
        /// The offline place-layer heal of stays without place layers.
        case geocodeHeal
    }

    /// Per effect, how many file entries it would have touched.
    var withheld: [Effect: Int] = [:]
}

/// Per-table accounting of a strict import: every entry the document holds
/// was written or archived.
nonisolated struct MigrationTally: Sendable, Equatable {
    var fileEntries = 0
    var imported = 0
    var archived = 0

    var unexplained: Int { fileEntries - imported - archived }
}

/// The result of `TripDataImporter.importForMigration(from:)`.
nonisolated struct MigrationImportOutcome: Sendable {
    var tallies: [BackupEntity: MigrationTally] = [:]
    var archived: [MigrationArchiveEntry] = []
    var sideEffects = MigrationSideEffects()

    subscript(entity: BackupEntity) -> MigrationTally {
        get { tallies[entity] ?? MigrationTally() }
        set { tallies[entity] = newValue }
    }

    /// Entries no count explains, over every table; zero after a strict import.
    var unexplained: Int { tallies.values.reduce(0) { $0 + $1.unexplained } }

    /// Archived rows per reason.
    var archivedByReason: [MigrationArchiveEntry.Reason: Int] {
        archived.reduce(into: [:]) { $0[$1.reason, default: 0] += 1 }
    }

    /// One line per table, for the log; counts only.
    var summary: String {
        tallies.keys.sorted().map { entity in
            let tally = tallies[entity]!
            return "\(entity.rawValue): \(tally.fileEntries) in file, \(tally.imported) imported, "
                + "\(tally.archived) archived"
        }.joined(separator: "; ")
    }
}

// MARK: - Strict parse

extension TripDataImporter {

    /// A trip entry as the strict parse reads it: the trip, and the first of
    /// its stays and titles that does not decode (the trip's own decoding
    /// drops those quietly).
    private nonisolated struct StrictTripEntry: Decodable {
        let trip: ExportTripSnapshot
        let firstUndecodableStay: Int?
        let firstUndecodableTitle: Int?

        private enum Keys: String, CodingKey { case stays, localizedTitles }

        init(from decoder: any Decoder) throws {
            trip = try ExportTripSnapshot(from: decoder)
            let container = try decoder.container(keyedBy: Keys.self)
            firstUndecodableStay = try container.decode(
                [BackupLossy<ExportStaySnapshot>].self, forKey: .stays
            ).firstIndex { $0.value == nil }
            if container.contains(.localizedTitles), try !container.decodeNil(forKey: .localizedTitles) {
                firstUndecodableTitle = try container.decode(
                    [BackupLossy<BackupLocalizedTitle>].self, forKey: .localizedTitles
                ).firstIndex { $0.value == nil }
            } else {
                firstUndecodableTitle = nil
            }
        }
    }

    /// `parse(_:policy:)` under `.migration`, after the format checks: every
    /// entry of every record section decodes or the parse throws a strict
    /// violation; nothing is admitted, clamped or bounded by size. The
    /// device-local extras (Favorites, Earlier Travels, preferences) are read
    /// as a user restore reads them: the strict import only records them.
    nonisolated static func parseForMigration(
        _ data: Data, members: [String: Range<Int>], formatVersion: Int
    ) throws -> ImportPayload {
        try checkNoRepeatedMembers(data, members: members)
        let decoder = BackupCoding.makeDecoder()
        func slice(_ range: Range<Int>) -> Data {
            data.subdata(in: (data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound))
        }
        func value<T: Decodable>(_ key: String, as type: T.Type) -> T? {
            members[key].flatMap { try? decoder.decode(T.self, from: slice($0)) }
        }
        /// Every element of the array member `key`, in order; the first one
        /// that does not decode throws. An absent member is empty.
        func entries<T: Decodable>(_ key: String, as type: T.Type) throws -> [T] {
            guard let range = members[key] else { return [] }
            var result: [T] = []
            do {
                try BackupJSONScanner.forEachChunk(
                    ofArrayAt: range, in: data, chunkSize: 256
                ) { chunk, _ in
                    for entry in try decoder.decode([BackupLossy<T>].self, from: chunk) {
                        guard let value = entry.value else {
                            throw StrictImportError.strictViolation(
                                section: key, index: result.count, reason: .undecodable)
                        }
                        result.append(value)
                    }
                }
            } catch let error as StrictImportError {
                throw error
            } catch {
                throw key == "trips" ? TripDataImportError.missingTripsArray : TripDataImportError.notJSON
            }
            return result
        }

        let tripEntries = try entries("trips", as: StrictTripEntry.self)
        for (index, entry) in tripEntries.enumerated() {
            if let stay = entry.firstUndecodableStay {
                throw StrictImportError.strictViolation(
                    section: "trips[\(index)].stays", index: stay, reason: .undecodable)
            }
            if let title = entry.firstUndecodableTitle {
                throw StrictImportError.strictViolation(
                    section: "trips[\(index)].localizedTitles", index: title, reason: .undecodable)
            }
        }
        let temporaryHomes = try entries("temporaryHomes", as: ImportedTemporaryHome.self)
        if let index = temporaryHomes.firstIndex(where: { $0.removedAt != nil }) {
            throw StrictImportError.strictViolation(
                section: "temporaryHomes", index: index, reason: .removalOnLiveEntry)
        }
        let removedTemporaryHomes = try entries("removedTemporaryHomes", as: ImportedTemporaryHome.self)
        if let index = removedTemporaryHomes.firstIndex(where: { $0.removedAt == nil }) {
            throw StrictImportError.strictViolation(
                section: "removedTemporaryHomes", index: index, reason: .skip(.noRemovalDate))
        }

        // The same device-local extras a user restore reads (`parse`).
        let favouriteTripIDs = Set((value("favouriteTripIDs", as: [BackupLossy<String>].self) ?? [])
            .prefix(BackupLimits.maxListEntries)
            .compactMap { $0.value.flatMap(UUID.init(uuidString:)) })
        let rememberedCountryCodes = RememberedCountriesStorage.normalized(
            (value("rememberedCountryCodes", as: [BackupLossy<String>].self) ?? [])
                .prefix(BackupLimits.maxListEntries).compactMap(\.value))
        let preferences = value("preferences", as: BackupPreferences.self) ?? BackupPreferences()

        return ImportPayload(
            formatVersion: formatVersion,
            trips: tripEntries.map(\.trip),
            malformedTrips: 0,
            malformedStays: 0,
            unassignedStays: try entries("unassignedStays", as: ImportedStay.self),
            homes: try entries("homes", as: ImportedHome.self),
            homeStays: try entries("homeStays", as: ImportedStay.self),
            homeAreaOverrides: try entries("homeAreaOverrides", as: ImportedOverride.self),
            routinePlaces: try entries("routinePlaces", as: ImportedRoutinePlace.self),
            visits: try entries("visits", as: ImportedVisit.self),
            temporaryHomes: temporaryHomes,
            removedTemporaryHomes: removedTemporaryHomes,
            hiddenPhotos: try entries("hiddenPhotos", as: ExportHiddenPhotoRecord.self).map(\.choice),
            pinnedPhotos: try entries("pinnedPhotos", as: ExportPinnedPhotoRecord.self).map(\.choice),
            favouriteTripIDs: favouriteTripIDs,
            rememberedCountryCodes: rememberedCountryCodes,
            yearWrapped: try entries("yearWrapped", as: ExportYearWrappedSnapshot.self),
            plannedTrips: try entries("plannedTrips", as: ExportPlannedTripSnapshot.self),
            photoImportStates: try entries("photoImportStates", as: ExportPhotoImportStateSnapshot.self),
            hexVisits: try entries("hexVisits", as: ExportHexVisitSnapshot.self),
            removedTrips: try entries("removedTrips", as: DissolvedTripRecord.self),
            preferences: preferences,
            pings: members["pings"].map { BackupPingSection(data: data, range: $0, strict: true) } ?? .empty,
            policy: .migration)
    }
}

// MARK: - Strict commit

extension TripDataImporter {

    /// The strict import (`.migration`): writes every row of `payload`, parsed
    /// with `parse(_:policy: .migration)`, into this importer's empty staging
    /// store exactly as the document holds it, in one transaction for the
    /// graph and one per ping chunk, every change stamped
    /// `StoreChangeRecord.migrated`. Throws `StrictImportError` for an entry
    /// it cannot write as stored, and the store's own error when a read or
    /// save fails (`StoreError.isRetryable` / `SQLiteError` say whether a new
    /// run may succeed). Needs no gate unit: call it outside `PipelineGate`.
    func importForMigration(from payload: ImportPayload) async throws -> MigrationImportOutcome {
        guard policy == .migration else {
            throw StrictImportError.strictViolation(section: "importer", index: 0, reason: .wrongPolicy)
        }
        guard payload.policy == .migration else {
            throw StrictImportError.strictViolation(section: "payload", index: 0, reason: .lenientPayload)
        }
        try Self.checkStrictIdentities(payload)
        guard try !modelContainer.isPopulated() else {
            throw StrictImportError.strictViolation(section: "store", index: 0, reason: .storeNotEmpty)
        }
        pendingGeocodeSnapshots = []
        unsavedGeocodeCandidates = []
        modelContext.changeOrigin = StoreChangeRecord.migrated

        var outcome = MigrationImportOutcome()
        outcome.sideEffects = Self.withheldSideEffects(of: payload)
        let encoder = BackupCoding.makeEncoder()

        func archive<Row: Encodable>(
            _ entity: BackupEntity, id: UUID, _ row: Row,
            reason: MigrationArchiveEntry.Reason, fields: [String]
        ) throws {
            outcome.archived.append(MigrationArchiveEntry(
                entity: entity, id: id, reason: reason, fields: fields, row: try encoder.encode(row)))
            outcome[entity].archived += 1
        }
        /// Counts the entry; archives it when it holds an unstorable value
        /// (read from `fieldsOf`, else the row) and says whether it did.
        func archivedUnstorable<Row: Encodable>(
            _ entity: BackupEntity, id: UUID, _ row: Row, fieldsOf record: Any? = nil
        ) throws -> Bool {
            outcome[entity].fileEntries += 1
            let fields = Self.unstorableFields(of: record ?? row)
            guard !fields.isEmpty else { return false }
            try archive(entity, id: id, row, reason: .unstorableValue, fields: fields)
            return true
        }
        func insert(_ entity: BackupEntity, _ row: some PersistentModel) {
            modelContext.insert(row)
            outcome[entity].imported += 1
        }
        func insertStay(_ imported: ImportedStay, trip: Trip?) throws {
            guard try !archivedUnstorable(.stay, id: imported.id, imported) else { return }
            let stay = Self.makeStay(imported, h3Index: imported.h3IndexRes6)
            stay.trip = trip
            insert(.stay, stay)
        }

        do {
            for imported in payload.trips {
                var bare = imported
                bare.stays = []
                bare.localizedTitles = []
                if try archivedUnstorable(.trip, id: imported.id, bare, fieldsOf: imported) {
                    // Its stays and titles go with it.
                    for stay in imported.stays {
                        outcome[.stay].fileEntries += 1
                        try archive(.stay, id: stay.id, stay, reason: .parentUnstorable, fields: [])
                    }
                    for title in imported.localizedTitles {
                        outcome[.tripTitleVariant].fileEntries += 1
                        try archive(.tripTitleVariant, id: title.id, title, reason: .parentUnstorable, fields: [])
                    }
                    continue
                }
                let trip = Self.makeTrip(imported)
                trip.aiGeneratedTitle = imported.aiGeneratedTitle
                trip.titleSourceRevision = imported.titleSourceRevision
                trip.aiGeneratedSummary = imported.aiGeneratedSummary
                trip.summaryGeneratedAt = imported.summaryGeneratedAt
                trip.summaryGenerationVersion = imported.summaryGenerationVersion
                trip.summarySourceRaw = imported.summarySourceRaw
                insert(.trip, trip)
                for stay in imported.stays { try insertStay(stay, trip: trip) }
                for title in imported.localizedTitles {
                    guard try !archivedUnstorable(.tripTitleVariant, id: title.id, title) else { continue }
                    insert(.tripTitleVariant, TripTitleVariant(
                        id: title.id, languageTag: title.languageTag, title: title.title,
                        sourceTitle: title.sourceTitle, sourceRevision: title.sourceRevision,
                        generationVersion: title.generationVersion, updatedAt: title.updatedAt,
                        trip: trip))
                }
            }
            for stay in payload.unassignedStays + payload.homeStays { try insertStay(stay, trip: nil) }

            for home in payload.homes {
                guard try !archivedUnstorable(.home, id: home.id, home) else { continue }
                insert(.home, Self.makeHome(home))
            }
            for home in payload.temporaryHomes + payload.removedTemporaryHomes {
                guard try !archivedUnstorable(.temporaryHome, id: home.id, home) else { continue }
                let row = Self.makeTemporaryHome(home, keptTripIDs: Set(home.keptTripIDs))
                row.removedAt = home.removedAt
                insert(.temporaryHome, row)
            }
            for place in payload.routinePlaces {
                guard try !archivedUnstorable(.routinePlace, id: place.id, place) else { continue }
                insert(.routinePlace, Self.makeRoutinePlace(place))
            }
            for row in payload.homeAreaOverrides {
                guard try !archivedUnstorable(.homeAreaOverride, id: row.id, row) else { continue }
                insert(.homeAreaOverride, Self.makeOverride(row))
            }
            for visit in payload.visits {
                guard try !archivedUnstorable(.visit, id: visit.id, visit) else { continue }
                insert(.visit, Self.makeVisit(visit))
            }
            for choice in payload.hiddenPhotos {
                guard try !archivedUnstorable(
                    .hiddenPhoto, id: choice.id, ExportHiddenPhotoRecord(choice), fieldsOf: choice
                ) else { continue }
                insert(.hiddenPhoto, Self.makeHiddenPhoto(choice))
            }
            for choice in payload.pinnedPhotos {
                guard try !archivedUnstorable(
                    .pinnedPhoto, id: choice.id, ExportPinnedPhotoRecord(choice), fieldsOf: choice
                ) else { continue }
                insert(.pinnedPhoto, Self.makePinnedPhoto(choice))
            }
            for record in payload.yearWrapped {
                guard try !archivedUnstorable(.yearWrapped, id: record.id, record) else { continue }
                insert(.yearWrapped, Self.makeYearWrapped(record))
            }
            for record in payload.plannedTrips {
                guard try !archivedUnstorable(.plannedTrip, id: record.id, record) else { continue }
                insert(.plannedTrip, Self.makePlannedTrip(record))
            }
            for record in payload.photoImportStates {
                guard try !archivedUnstorable(.photoImportState, id: record.id, record) else { continue }
                insert(.photoImportState, Self.makePhotoImportState(record))
            }
            for cell in payload.hexVisits {
                guard try !archivedUnstorable(.hexVisit, id: cell.id, cell) else { continue }
                insert(.hexVisit, Self.makeHexVisit(cell))
            }

            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }

        try restorePingsForMigration(payload.pings, into: &outcome)
        logger.info("Migration import: \(outcome.summary, privacy: .public); archived \(outcome.archived.count, privacy: .public)")
        return outcome
    }

    /// The strict ping pass: each chunk in its own context and transaction.
    /// A repeated id throws; a ping holding NaN is archived.
    private func restorePingsForMigration(
        _ section: BackupPingSection, into outcome: inout MigrationImportOutcome
    ) throws {
        var seen = Set<UUID>()
        var index = 0
        let encoder = BackupCoding.makeEncoder()
        try section.forEachChunk { pings, _ in
            try autoreleasepool {
                let context = ModelContext(modelContainer)
                context.autosaveEnabled = false
                context.changeOrigin = StoreChangeRecord.migrated
                var inserted = 0
                for ping in pings {
                    defer { index += 1 }
                    guard seen.insert(ping.id).inserted else {
                        throw StrictImportError.strictViolation(
                            section: "pings", index: index, reason: .skip(.duplicateInFile))
                    }
                    outcome[.locationPing].fileEntries += 1
                    let fields = Self.unstorableFields(of: ping)
                    guard fields.isEmpty else {
                        outcome.archived.append(MigrationArchiveEntry(
                            entity: .locationPing, id: ping.id, reason: .unstorableValue,
                            fields: fields, row: try encoder.encode(ping)))
                        outcome[.locationPing].archived += 1
                        continue
                    }
                    context.insert(Self.makePing(ping))
                    inserted += 1
                }
                guard inserted > 0 else { return }
                do {
                    try context.save()
                } catch {
                    context.rollback()
                    throw error
                }
                outcome[.locationPing].imported += inserted
            }
        }
    }

    /// The attribute names of `value` (a backup record) holding NaN, in a
    /// Double or a Date, optional or not. Nested records are not read.
    /// Throws `.repeatedMember` when a root member is named twice.
    /// `BackupJSONScanner.members` keeps one value range per name, so the
    /// text between consecutive kept values must be exactly one separator
    /// and one key; anything more is a value the map dropped.
    nonisolated static func checkNoRepeatedMembers(
        _ data: Data, members: [String: Range<Int>]
    ) throws {
        let ordered = members.sorted { $0.value.lowerBound < $1.value.lowerBound }
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            func isSpace(_ byte: UInt8) -> Bool {
                byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
            }
            func skipSpace(_ index: inout Int, _ end: Int) {
                while index < end, isSpace(bytes[index]) { index += 1 }
            }
            /// Whether `start..<end` is `ws opener ws "key" ws : ws`.
            func isSingleKey(_ start: Int, _ end: Int, opener: UInt8) -> Bool {
                var index = start
                skipSpace(&index, end)
                guard index < end, bytes[index] == opener else { return false }
                index += 1
                skipSpace(&index, end)
                guard index < end, bytes[index] == UInt8(ascii: "\"") else { return false }
                index += 1
                while index < end, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard index < end else { return false }
                index += 1
                skipSpace(&index, end)
                guard index < end, bytes[index] == UInt8(ascii: ":") else { return false }
                index += 1
                skipSpace(&index, end)
                return index == end
            }
            /// The first key in `start..<end`: the name whose earlier value was dropped.
            func firstKey(_ start: Int, _ end: Int) -> String? {
                var index = start
                while index < end, bytes[index] != UInt8(ascii: "\"") { index += 1 }
                let keyStart = index + 1
                index = keyStart
                while index < end, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard index < end else { return nil }
                return String(decoding: UnsafeBufferPointer(rebasing: bytes[keyStart..<index]), as: UTF8.self)
            }
            var previousEnd = 0
            for (offset, member) in ordered.enumerated() {
                let opener = offset == 0 ? UInt8(ascii: "{") : UInt8(ascii: ",")
                guard isSingleKey(previousEnd, member.value.lowerBound, opener: opener) else {
                    throw StrictImportError.strictViolation(
                        section: firstKey(previousEnd, member.value.lowerBound) ?? member.key,
                        index: 0, reason: .repeatedMember)
                }
                previousEnd = member.value.upperBound
            }
        }
    }

    nonisolated static func unstorableFields(of value: Any) -> [String] {
        Mirror(reflecting: value).children.compactMap { child in
            guard let label = child.label else { return nil }
            switch child.value {
            case let number as Double: return number.isNaN ? label : nil
            case let date as Date: return date.timeIntervalSinceReferenceDate.isNaN ? label : nil
            default: return nil
            }
        }
    }

    /// The document's identities as the store holds them: one row per id in
    /// each table, one hex cell per H3 index and one recap per year, each
    /// under its natural-key id, and no temporary home both live and removed.
    /// The first breach throws, before anything is written.
    nonisolated static func checkStrictIdentities(_ payload: ImportPayload) throws {
        func unique<S: Sequence>(_ section: (Int) -> String, _ ids: S) throws where S.Element == UUID {
            var seen = Set<UUID>()
            for (index, id) in ids.enumerated() where !seen.insert(id).inserted {
                throw StrictImportError.strictViolation(
                    section: section(index), index: index, reason: .skip(.duplicateInFile))
            }
        }
        func unique<S: Sequence>(_ section: String, _ ids: S) throws where S.Element == UUID {
            try unique({ _ in section }, ids)
        }

        try unique("trips", payload.trips.map(\.id))
        // Stays and titles are unique across the whole store, not per trip.
        var stayIDs = Set<UUID>()
        var titleIDs = Set<UUID>()
        for (tripIndex, trip) in payload.trips.enumerated() {
            for (index, stay) in trip.stays.enumerated() where !stayIDs.insert(stay.id).inserted {
                throw StrictImportError.strictViolation(
                    section: "trips[\(tripIndex)].stays", index: index, reason: .skip(.duplicateInFile))
            }
            for (index, title) in trip.localizedTitles.enumerated() where !titleIDs.insert(title.id).inserted {
                throw StrictImportError.strictViolation(
                    section: "trips[\(tripIndex)].localizedTitles", index: index, reason: .skip(.duplicateInFile))
            }
        }
        for (section, stays) in [("unassignedStays", payload.unassignedStays), ("homeStays", payload.homeStays)] {
            for (index, stay) in stays.enumerated() where !stayIDs.insert(stay.id).inserted {
                throw StrictImportError.strictViolation(
                    section: section, index: index, reason: .skip(.duplicateInFile))
            }
        }
        try unique("homes", payload.homes.map(\.id))
        try unique("temporaryHomes", payload.temporaryHomes.map(\.id))
        try unique("removedTemporaryHomes", payload.removedTemporaryHomes.map(\.id))
        let liveTemporaryHomeIDs = Set(payload.temporaryHomes.map(\.id))
        if let index = payload.removedTemporaryHomes.firstIndex(where: { liveTemporaryHomeIDs.contains($0.id) }) {
            throw StrictImportError.strictViolation(
                section: "removedTemporaryHomes", index: index, reason: .skip(.removedInFile))
        }
        try unique("routinePlaces", payload.routinePlaces.map(\.id))
        try unique("homeAreaOverrides", payload.homeAreaOverrides.map(\.id))
        try unique("visits", payload.visits.map(\.id))
        try unique("hiddenPhotos", payload.hiddenPhotos.map(\.id))
        try unique("pinnedPhotos", payload.pinnedPhotos.map(\.id))
        try unique("plannedTrips", payload.plannedTrips.map(\.id))
        try unique("photoImportStates", payload.photoImportStates.map(\.id))
        try unique("yearWrapped", payload.yearWrapped.map(\.id))
        try unique("hexVisits", payload.hexVisits.map(\.id))

        var years = Set<Int>()
        for (index, record) in payload.yearWrapped.enumerated() {
            guard years.insert(record.year).inserted else {
                throw StrictImportError.strictViolation(
                    section: "yearWrapped", index: index, reason: .repeatedNaturalKey)
            }
            guard record.id == BackupNaturalKey.id(entity: .yearWrapped, key: String(record.year)) else {
                throw StrictImportError.strictViolation(
                    section: "yearWrapped", index: index, reason: .naturalKeyMismatch)
            }
        }
        var cells = Set<String>()
        for (index, cell) in payload.hexVisits.enumerated() {
            guard cells.insert(cell.h3Index).inserted else {
                throw StrictImportError.strictViolation(
                    section: "hexVisits", index: index, reason: .repeatedNaturalKey)
            }
            guard cell.id == BackupNaturalKey.id(entity: .hexVisit, key: cell.h3Index) else {
                throw StrictImportError.strictViolation(
                    section: "hexVisits", index: index, reason: .naturalKeyMismatch)
            }
        }
    }

    /// What a user restore of `payload` into an empty store would write to
    /// this device's side state (`MigrationSideEffects`), counted per effect.
    nonisolated static func withheldSideEffects(of payload: ImportPayload) -> MigrationSideEffects {
        let stays = payload.trips.flatMap(\.stays) + payload.unassignedStays + payload.homeStays
        let counts: [MigrationSideEffects.Effect: Int] = [
            .homeAliases: payload.homes.count,
            .coverageReconciliation: payload.temporaryHomes.count + payload.removedTemporaryHomes.count,
            .removedTripsQueue: payload.removedTrips.count,
            .latchClears: stays.count + payload.visits.count,
            .titleFingerprint: payload.trips.count,
            .generatedTitleInvalidation: payload.trips.count,
            .favourites: payload.favouriteTripIDs.count,
            .rememberedCountries: payload.rememberedCountryCodes.count,
            .geocodeHeal: stays.filter {
                $0.administrativeArea == nil && $0.metroName == nil && $0.islandName == nil
            }.count,
        ]
        var effects = MigrationSideEffects()
        effects.withheld = counts.filter { $0.value > 0 }
        return effects
    }
}
