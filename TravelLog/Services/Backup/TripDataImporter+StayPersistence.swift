//
//  TripDataImporter+StayPersistence.swift
//  TravelLog
//

import Foundation
import CoreLocation
import os.log

extension TripDataImporter {

    func pendingGeocodes() -> [PendingGeocode] { pendingGeocodeSnapshots }

    #if DEBUG
    /// Heals the first row with `stayID` as the store holds it now.
    func applyGeocodeHealForTesting(
        stayID: UUID,
        result: GeocodeResolver.Result
    ) -> Int {
        let context = ModelContext(modelContainer)
        guard let stay = try? context.fetch(FetchDescriptor<Stay>(
            predicate: #Predicate { $0.id == stayID })).first else { return 0 }
        return applyGeocodeHeals([(PendingGeocode(stay), result)])
    }

    func applyGeocodeHealForTesting(
        _ witness: PendingGeocode,
        result: GeocodeResolver.Result
    ) -> Int {
        applyGeocodeHeals([(witness, result)])
    }
    #endif

    /// Phase 2 of a restore: heal the offline place layers for the
    /// just-inserted stays WITHOUT any gate unit spanning the geocode
    /// awaits. Gate discipline lives INSIDE this method (the
    /// `TransitInferer.recorroborateUnknownLegs` shape): resolution runs
    /// ungated against the offline resolver, and writes land through
    /// short per-chunk gate units that re-read each witnessed row and
    /// re-validate it (`PendingGeocode.matches`) — so a queued background
    /// SLC wake-ping save can interleave between chunks. Callers must invoke
    /// this OUTSIDE any PipelineGate unit (the gate is non-reentrant).
    /// Returns the number of stays healed.
    @discardableResult
    func healPendingGeocodes(
        _ pending: [PendingGeocode], gate: PipelineGate = .shared
    ) async -> Int {
        guard !pending.isEmpty else { return 0 }

        // Ungated resolution phase. Each answer travels with the witness it
        // was resolved for, re-checked at apply time; a resolver miss
        // (remote area) leaves the nils — idempotent.
        var resolutions: [(witness: PendingGeocode, result: GeocodeResolver.Result)] = []
        for snapshot in pending {
            if let r = await GeocodeResolver.shared.resolve(
                latitude: snapshot.latitude, longitude: snapshot.longitude
            ) {
                resolutions.append((snapshot, r))
            }
        }
        guard !resolutions.isEmpty else { return 0 }

        var healed = 0
        let chunkSize = 25
        var index = 0
        while index < resolutions.count {
            let chunk = Array(resolutions[index ..< min(index + chunkSize, resolutions.count)])
            index += chunk.count
            healed += await gate.runReturning(touching: [.stay, .trip]) {
                await self.applyGeocodeHeals(chunk)
            }
        }
        return healed
    }

    /// Gated apply for one heal chunk: re-read each witnessed physical row,
    /// apply only where it still matches its witness (another lane may have
    /// moved, replaced, geocoded or deleted it while no gate was held; a
    /// same-id twin is another row), write, refresh affected trip summaries,
    /// save once. The rows are read in a fresh context: this actor's own
    /// keeps the rows it inserted cached, so a centroid another context
    /// moved since could still read as the witnessed one there.
    private func applyGeocodeHeals(
        _ chunk: [(witness: PendingGeocode, result: GeocodeResolver.Result)]
    ) -> Int {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let ids = Array(Set(chunk.map(\.witness.stayID)))
        let predicate = #Predicate<Stay> { ids.contains($0.id) }
        // A failed read heals nothing: the stays keep their nils.
        guard let fetched = try? context.fetch(FetchDescriptor<Stay>(predicate: predicate)) else {
            return 0
        }
        let staysByRow = Dictionary(
            fetched.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
        var healed = 0
        var titleSnapshots:
            [ObjectIdentifier: TripTitleStore.ParentSemanticSnapshot] = [:]
        for (witness, r) in chunk {
            guard let stay = staysByRow[witness.persistentID], witness.matches(stay) else {
                continue
            }
            if let trip = stay.trip {
                let identity = ObjectIdentifier(trip)
                if titleSnapshots[identity] == nil {
                    titleSnapshots[identity] =
                        TripTitleStore.ParentSemanticSnapshot(
                            trip: trip,
                            semantic: TripTitleStore.semanticSnapshot(for: trip))
                }
            }
            if stay.locality == nil, r.bestLocalityName != nil {
                stay.locality = r.localityForStorage
            }
            stay.administrativeArea = r.administrativeArea
            stay.metroName = r.metroName
            stay.islandName = r.islandName
            stay.subLocality = stay.subLocality ?? r.subLocalityName
            stay.country = stay.country ?? r.country
            stay.isoCountryCode = stay.isoCountryCode ?? r.isoCountryCode
            healed += 1
        }
        guard healed > 0 else { return 0 }
        // Refresh every healed parent, even with unchanged title inputs;
        // imports may keep a summary built without the home-place filter.
        // A parent owed a later pass (`TripTitleStore.mayDeriveSummary`) keeps it.
        let hydrating = TripTitleStore.storeMayBeHydrating(context.container)
        for snapshot in titleSnapshots.values {
            let trip = snapshot.trip
            guard !trip.isDeleted,
                  snapshot.semantic == TripTitleStore.semanticSnapshot(for: trip) else {
                continue
            }
            guard TripTitleStore.mayDeriveSummary(
                holdsNamedStays: TripTitleStore.heldItsNamedStays(snapshot),
                storeMayBeHydrating: hydrating) else {
                TripTitleStore.oweSummaryRefresh()
                continue
            }
            trip.recomputeSummary()
        }
        _ = try? TripTitleStore.invalidateChangedParentTitles(
            from: Array(titleSnapshots.values), in: context)
        do {
            try context.save()
        } catch {
            context.rollback()
            logger.error("JSON import geocode heal save failed: \(error.localizedDescription)")
            return 0
        }
        return healed
    }

    /// A restored stay's airport flag. Derived, so stamped from the restored
    /// centroid with the bundled dataset, as live clustering and import
    /// attachment do: a backup made before an airport joined the dataset
    /// carries a stale false, and the one-shot airport backfill is latched on
    /// a used device. The file's flag stands only when the dataset did not load.
    func restoredIsAirport(_ importedStay: ImportedStay) -> Bool {
        AirportDetector.shared.airportCount > 0
            ? AirportDetector.shared.isNearAirport(CLLocationCoordinate2D(
                latitude: importedStay.centroidLatitude, longitude: importedStay.centroidLongitude))
            : importedStay.isAirport
    }

    /// Builds and inserts one restored stay (user restore), without trip
    /// linking: shared by the per-trip loop and the tripless loop so the two
    /// paths cannot drift. The row starts as stored (`makeStay`); then an
    /// unknown category reads as unclassified, provenance stays only on a
    /// home stay, `isAirport` is stamped from the bundled airports, and a
    /// stay with no offline place layers is queued for the heal. The
    /// `.migration` policy keeps each of these as stored.
    func insertImportedStay(
        _ importedStay: ImportedStay, h3Index: String, retainedRevisions: [UUID: Int]
    ) -> Stay {
        let stay = Self.makeStay(importedStay, h3Index: h3Index)
        if StayCategory(rawValue: importedStay.categoryRaw) == nil {
            stay.categoryRaw = StayCategory.unclassified.rawValue
        }
        // Provenance describes a home stamp; any other stay takes none. Its
        // revision rides with it, clamped to the declaration this import
        // keeps (`retainedTemporaryHomeRevisions`).
        if stay.category == .home, let id = importedStay.temporaryHomeID {
            let revision = importedStay.temporaryHomeRevision.map { revision in
                retainedRevisions[id].map { min(revision, $0) } ?? revision
            }
            stay.setTemporaryHomeProvenance(id, revision: revision)
        } else {
            stay.setTemporaryHomeProvenance(nil, revision: nil)
        }
        stay.isAirport = restoredIsAirport(importedStay)
        // The one-shot geocoder backfills are LATCHED on any previously used
        // device, so a stay without place layers would keep them nil forever.
        // The heal itself runs AFTER the import's gate unit ends (per-stay
        // resolver awaits inside one held unit would starve queued SLC
        // wake-ping saves); here we only note the candidates. Their
        // witnesses are taken once a save commits them (`save()`): only then
        // is the row's id durable.
        if stay.administrativeArea == nil, stay.metroName == nil,
           stay.islandName == nil {
            unsavedGeocodeCandidates.append(stay)
        }
        modelContext.insert(stay)
        return stay
    }

    /// Restores the file's hex cells in this context, keyed by H3 cell (the
    /// store's natural key; legacy stores can carry one migration-default id
    /// on several cells, so a file id names no single cell). A cell the store
    /// holds absorbs the file's entries (`absorbHexVisit`) and
    /// keeps its own id; any other lands once, its same-cell entries merged
    /// into it, under its natural-key id (`BackupNaturalKey`). Throws on a
    /// failed lookup: treating it as absence would write a second row for a
    /// cell the store holds. Returns how many rows landed or changed.
    func restoreHexVisits(_ cells: [ExportHexVisitSnapshot], ledger: inout RestoreLedger) throws -> Int {
        guard !cells.isEmpty else { return 0 }
        #if DEBUG
        hexVisitFetchCallCountForTesting += 1
        if failingHexVisitFetchCallForTesting == hexVisitFetchCallCountForTesting {
            failingHexVisitFetchCallForTesting = nil
            throw CocoaError(.fileReadUnknown)
        }
        #endif
        let stored = try modelContext.fetch(FetchDescriptor<HexVisit>())
        let plan = Self.hexVisitRestorePlan(cells, stored: TripDataExporter.makeHexVisitSnapshots(from: stored))
        let storedByID = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for merged in plan.changedRows {
            guard let row = storedByID[merged.id] else { continue }
            row.firstVisited = merged.firstVisited
            row.lastVisited = merged.lastVisited
            row.visitCount = merged.visitCount
            row.locality = merged.locality
            row.country = merged.country
            row.isoCountryCode = merged.isoCountryCode
        }
        for cell in plan.newRows {
            modelContext.insert(Self.makeHexVisit(cell))
        }
        ledger.entries(.hexVisit, cells.count)
        ledger.imported(.hexVisit, plan.imported)
        ledger.merged(.hexVisit, plan.merged)
        return plan.rowsWritten
    }

    /// What a restore writes for the file's hex cells (`restoreHexVisits`);
    /// the preview counts with the same plan.
    nonisolated struct HexVisitRestorePlan: Sendable {
        /// Cells the store lacks, one row each, under their natural-key id.
        var newRows: [ExportHexVisitSnapshot] = []
        /// Stored cells the file's entries change, under the stored id.
        var changedRows: [ExportHexVisitSnapshot] = []
        /// Entries that landed as a new row.
        var imported = 0
        /// Entries folded into a stored cell or into an earlier entry's row.
        var merged = 0

        var rowsWritten: Int { newRows.count + changedRows.count }
    }

    nonisolated static func hexVisitRestorePlan(
        _ entries: [ExportHexVisitSnapshot], stored: [ExportHexVisitSnapshot]
    ) -> HexVisitRestorePlan {
        var storedByCell: [String: ExportHexVisitSnapshot] = [:]
        for row in stored.sorted(by: { $0.id.uuidString < $1.id.uuidString })
        where storedByCell[row.h3Index] == nil {
            storedByCell[row.h3Index] = row
        }
        var plan = HexVisitRestorePlan()
        let byCell = Dictionary(grouping: entries, by: \.h3Index)
        for h3 in byCell.keys.sorted() {
            // The deduplicator's donor order (by id), then the entry's own
            // fields, so entries sharing a legacy id still order the same on
            // every run: the nil-fill fields take the first donor's value.
            let group = byCell[h3]!.sorted {
                ($0.id.uuidString, $0.firstVisited, $0.lastVisited, $0.visitCount)
                    < ($1.id.uuidString, $1.firstVisited, $1.lastVisited, $1.visitCount)
            }
            if let row = storedByCell[h3] {
                var merged = row
                for entry in group { absorbHexVisit(entry, into: &merged) }
                plan.merged += group.count
                if merged != row { plan.changedRows.append(merged) }
            } else {
                var merged = group[0]
                merged.id = BackupNaturalKey.id(entity: .hexVisit, key: h3)
                for entry in group.dropFirst() { absorbHexVisit(entry, into: &merged) }
                plan.imported += 1
                plan.merged += group.count - 1
                plan.newRows.append(merged)
            }
        }
        return plan
    }

    /// Merges a donor into a survivor of the same cell: earliest
    /// first entry, latest last, the larger re-entry count (idempotent), a
    /// missing locality filled, and the (country, ISO code) pair kept
    /// consistent: an empty pair takes the donor's, a half pair is completed
    /// only from a donor that agrees.
    nonisolated static func absorbHexVisit(
        _ donor: ExportHexVisitSnapshot, into survivor: inout ExportHexVisitSnapshot
    ) {
        survivor.firstVisited = min(survivor.firstVisited, donor.firstVisited)
        survivor.lastVisited = max(survivor.lastVisited, donor.lastVisited)
        survivor.visitCount = max(survivor.visitCount, donor.visitCount)
        if survivor.locality == nil { survivor.locality = donor.locality }
        if survivor.country == nil, survivor.isoCountryCode == nil {
            survivor.country = donor.country
            survivor.isoCountryCode = donor.isoCountryCode
        } else if survivor.isoCountryCode == nil,
                  donor.country == nil || donor.country == survivor.country {
            survivor.isoCountryCode = donor.isoCountryCode
        } else if survivor.country == nil,
                  donor.isoCountryCode == nil || donor.isoCountryCode == survivor.isoCountryCode {
            survivor.country = donor.country
        }
    }

    /// What a restore writes for the file's Wrapped recaps: one row per year
    /// (the store's natural key). The file carries every generation; as
    /// `SyncMerge.yearWrapped` merges two copies, the newest generation's content
    /// set (narrative and its source, stats, both coverages, generatedAt)
    /// moves as a whole and the earliest `viewedAt` is kept. A year the store
    /// holds keeps its row and id; any other lands under its natural-key id.
    nonisolated struct YearWrappedRestorePlan: Sendable {
        var newRows: [ExportYearWrappedSnapshot] = []
        var changedRows: [ExportYearWrappedSnapshot] = []
        var imported = 0
        var merged = 0

        var rowsWritten: Int { newRows.count + changedRows.count }
    }

    nonisolated static func yearWrappedRestorePlan(
        _ entries: [ExportYearWrappedSnapshot], stored: [ExportYearWrappedSnapshot]
    ) -> YearWrappedRestorePlan {
        // Newest generation first: generatedAt, then the id
        // (`YearWrapped.presented`'s order).
        func isNewer(_ a: ExportYearWrappedSnapshot, _ b: ExportYearWrappedSnapshot) -> Bool {
            if a.generatedAt != b.generatedAt { return a.generatedAt > b.generatedAt }
            return a.id.uuidString > b.id.uuidString
        }
        var storedByYear: [Int: ExportYearWrappedSnapshot] = [:]
        for row in stored.sorted(by: { $0.id.uuidString > $1.id.uuidString })
        where storedByYear[row.year] == nil {
            storedByYear[row.year] = row
        }
        var plan = YearWrappedRestorePlan()
        let byYear = Dictionary(grouping: entries, by: \.year)
        for year in byYear.keys.sorted() {
            let group = byYear[year]!
            let storedRow = storedByYear[year]
            let candidates = group + (storedRow.map { [$0] } ?? [])
            let donor = candidates.max { isNewer($1, $0) }!
            var row = storedRow ?? donor
            if storedRow == nil { row.id = BackupNaturalKey.id(entity: .yearWrapped, key: String(year)) }
            row.generatedAt = donor.generatedAt
            row.statsData = donor.statsData
            row.yearNarrative = donor.yearNarrative
            row.yearNarrativeSourceRaw = donor.yearNarrativeSourceRaw
            row.weatherCoverage = donor.weatherCoverage
            row.transitCoverage = donor.transitCoverage
            row.viewedAt = candidates.compactMap(\.viewedAt).min()
            if let storedRow {
                plan.merged += group.count
                if row != storedRow { plan.changedRows.append(row) }
            } else {
                plan.imported += 1
                plan.merged += group.count - 1
                plan.newRows.append(row)
            }
        }
        return plan
    }

    /// Inserts the file's Wrapped recaps (one per year, `yearWrappedRestorePlan`),
    /// planned trips and photo-import states whose ids the store lacks, as
    /// stored. A photo-import state lands only into a store holding none: it
    /// is one row per library, and the store's own row is this device's live
    /// import. Throws on a failed identity read. Returns how many rows landed
    /// or changed.
    func restoreRecords(_ payload: ImportPayload, ledger: inout RestoreLedger) throws -> Int {
        var inserted = 0
        if !payload.yearWrapped.isEmpty {
            let stored: [YearWrapped] = try fetchIdentityRows(FetchDescriptor<YearWrapped>())
            let plan = Self.yearWrappedRestorePlan(
                payload.yearWrapped, stored: TripDataExporter.makeYearWrappedSnapshots(from: stored))
            let storedByID = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for record in plan.changedRows {
                guard let row = storedByID[record.id] else { continue }
                Self.applyWrappedContent(record, to: row)
            }
            for record in plan.newRows {
                modelContext.insert(Self.makeYearWrapped(record))
            }
            inserted += plan.rowsWritten
            ledger.entries(.yearWrapped, payload.yearWrapped.count)
            ledger.imported(.yearWrapped, plan.imported)
            ledger.merged(.yearWrapped, plan.merged)
        }
        if !payload.plannedTrips.isEmpty {
            let storedIDs = try fetchExistingIDs(FetchDescriptor<PlannedTrip>(), id: \.id)
            var known = storedIDs
            ledger.entries(.plannedTrip, payload.plannedTrips.count)
            for record in payload.plannedTrips {
                guard known.insert(record.id).inserted else {
                    ledger.skipped(.plannedTrip, storedIDs.contains(record.id) ? .alreadyStored : .duplicateInFile)
                    continue
                }
                modelContext.insert(Self.makePlannedTrip(record))
                inserted += 1
                ledger.imported(.plannedTrip)
            }
        }
        if !payload.photoImportStates.isEmpty {
            let held = try fetchExistingIDs(FetchDescriptor<PhotoImportState>(), id: \.id)
            ledger.entries(.photoImportState, payload.photoImportStates.count)
            if held.isEmpty {
                var known = Set<UUID>()
                for record in payload.photoImportStates {
                    guard known.insert(record.id).inserted else {
                        ledger.skipped(.photoImportState, .duplicateInFile)
                        continue
                    }
                    modelContext.insert(Self.makePhotoImportState(record))
                    inserted += 1
                    ledger.imported(.photoImportState)
                }
            } else {
                ledger.skipped(.photoImportState, .storeHoldsImportState, payload.photoImportStates.count)
            }
        }
        return inserted
    }

    /// The generation-time content set, the view stamp and the year.
    static func applyWrappedContent(_ record: ExportYearWrappedSnapshot, to row: YearWrapped) {
        row.year = record.year
        row.generatedAt = record.generatedAt
        row.viewedAt = record.viewedAt
        row.statsData = record.statsData
        row.yearNarrative = record.yearNarrative
        row.yearNarrativeSourceRaw = record.yearNarrativeSourceRaw
        row.weatherCoverage = record.weatherCoverage
        row.transitCoverage = record.transitCoverage
    }

    /// Inserts the file's pings the store lacks, as stored, one chunk per
    /// context and save: a 15-year history never sits in one context. A ping
    /// id already stored (or earlier in its chunk) is skipped; a later chunk
    /// sees an earlier one's saved rows. Pings link to nothing, so a chunk
    /// commits on its own; a re-import fills what a failed run left.
    /// A skipped id found in the store counts as a file duplicate when the
    /// store held no ping before this pass (only an earlier chunk can have
    /// written it), else as already stored.
    func restorePings(
        _ section: BackupPingSection, ledger: inout RestoreLedger
    ) -> (inserted: Int, failed: Bool) {
        var inserted = 0
        var tally = RestoreLedger()
        do {
            let storeHeldPings = try ModelContext(modelContainer).fetchCount(FetchDescriptor<LocationPing>()) > 0
            try section.forEachChunk { pings, malformed in
                tally.entries(.locationPing, pings.count + malformed)
                tally.skipped(.locationPing, .malformed, malformed)
                try autoreleasepool {
                    let context = ModelContext(modelContainer)
                    context.autosaveEnabled = false
                    let ids = pings.map(\.id)
                    var descriptor = FetchDescriptor<LocationPing>(
                        predicate: #Predicate { ids.contains($0.id) })
                    descriptor.propertiesToFetch = [\.id]
                    let storedIDs = Set(try context.fetch(descriptor).map(\.id))
                    var known = storedIDs
                    var chunkInserted = 0
                    var chunkSkips: [RestoreSkipReason: Int] = [:]
                    for ping in pings {
                        guard known.insert(ping.id).inserted else {
                            let reason: RestoreSkipReason = storedIDs.contains(ping.id) && storeHeldPings
                                ? .alreadyStored : .duplicateInFile
                            chunkSkips[reason, default: 0] += 1
                            continue
                        }
                        context.insert(Self.makePing(ping))
                        chunkInserted += 1
                    }
                    for (reason, count) in chunkSkips { tally.skipped(.locationPing, reason, count) }
                    guard chunkInserted > 0 else { return }
                    #if DEBUG
                    pingChunkSaveCountForTesting += 1
                    if failingPingChunkSaveForTesting == pingChunkSaveCountForTesting {
                        failingPingChunkSaveForTesting = nil
                        context.rollback()
                        throw CocoaError(.fileWriteUnknown)
                    }
                    #endif
                    try context.save()
                    inserted += chunkInserted
                    tally.imported(.locationPing, chunkInserted)
                }
            }
        } catch {
            logger.error("JSON import ping chunk failed: \(error.localizedDescription)")
            return (inserted, true)
        }
        ledger[.locationPing] = tally[.locationPing]
        return (inserted, false)
    }

    // MARK: Row builders

    // Each builds one row with every stored field of its backup record as
    // the record holds it, and inserts nothing. Both policies build rows
    // here, so a field can't land under one and be lost under the other; a
    // user restore applies its normalizers to the result.

    /// A stay row, under `h3Index`. Made at placeholder times so the model's
    /// own duration arithmetic never reads the record's; the stored times and
    /// duration are the record's.
    static func makeStay(_ imported: ImportedStay, h3Index: String) -> Stay {
        let stay = Stay(
            startTime: .distantPast,
            endTime: .distantPast,
            centroidLatitude: imported.centroidLatitude,
            centroidLongitude: imported.centroidLongitude,
            h3IndexRes6: h3Index,
            pingCount: imported.pingCount,
            distanceFromHomeKm: imported.distanceFromHomeKm,
            pingIDs: [],
            source: .liveSLC,
            timeZoneIdentifier: imported.timeZoneIdentifier)
        stay.id = imported.id
        stay.startTime = imported.startTime
        stay.endTime = imported.endTime
        stay.sourceRaw = imported.sourceRaw
        stay.durationMinutes = imported.durationMinutes
        stay.pingIDsString = imported.pingIDsString
        stay.categoryRaw = imported.categoryRaw
        stay.temporaryHomeID = imported.temporaryHomeID
        stay.temporaryHomeRevision = imported.temporaryHomeRevision
        stay.userOverridden = imported.userOverridden
        stay.continuesPreviousTrip = imported.continuesPreviousTrip
        stay.orderInTrip = imported.orderInTrip
        stay.isAirport = imported.isAirport
        stay.locality = imported.locality
        stay.country = imported.country
        stay.isoCountryCode = imported.isoCountryCode
        stay.administrativeArea = imported.administrativeArea
        stay.subLocality = imported.subLocality
        stay.metroName = imported.metroName
        stay.islandName = imported.islandName
        stay.transitFromPreviousRaw = imported.transitFromPreviousRaw
        stay.distanceFromPreviousKm = imported.distanceFromPreviousKm
        stay.stepsWalked = imported.stepsWalked
        stay.weatherConditionRaw = imported.weatherConditionRaw
        stay.avgTemperatureC = imported.avgTemperatureC
        stay.precipitationMm = imported.precipitationMm
        stay.weatherData = imported.weatherData
        stay.dayKey = imported.dayKey
        return stay
    }

    /// A trip row with its own fields, `keptByTemporaryHome` as stored. The
    /// title, summary and their provenance are left to the caller: a user
    /// restore restores them only for a trip it brings back whole.
    static func makeTrip(_ imported: ImportedTrip) -> Trip {
        let trip = Trip(startDate: imported.startDate)
        trip.id = imported.id
        trip.sourceRaw = imported.sourceRaw
        trip.endDate = imported.endDate
        trip.isComplete = imported.isComplete
        trip.classifiedByAI = imported.classifiedByAI
        trip.userEdited = imported.userEdited
        trip.keptByTemporaryHome = imported.keptByTemporaryHome
        trip.customName = imported.customName
        trip.destinationSummary = imported.destinationSummary
        trip.countryCodes = imported.countryCodes
        return trip
    }

    /// A temporary-home row holding `keptTripIDs` (its removal is the caller's).
    static func makeTemporaryHome(
        _ imported: ImportedTemporaryHome, keptTripIDs: Set<UUID>
    ) -> TemporaryHome {
        let temporaryHome = TemporaryHome(
            label: imported.label,
            latitude: imported.latitude, longitude: imported.longitude,
            startedAt: imported.startedAt, endedAt: imported.endedAt)
        temporaryHome.id = imported.id
        temporaryHome.radiusKm = imported.radiusKm
        temporaryHome.locality = imported.locality
        temporaryHome.administrativeArea = imported.administrativeArea
        temporaryHome.country = imported.country
        temporaryHome.isoCountryCode = imported.isoCountryCode
        temporaryHome.timeZoneIdentifier = imported.timeZoneIdentifier
        temporaryHome.createdAt = imported.createdAt
        temporaryHome.modifiedAt = imported.modifiedAt
        temporaryHome.coverageRevision = imported.coverageRevision
        for tripID in keptTripIDs { temporaryHome.addKeptTrip(tripID) }
        return temporaryHome
    }

    static func makeHome(_ imported: ImportedHome) -> Home {
        let home = Home(
            label: imported.label,
            latitude: imported.latitude, longitude: imported.longitude,
            radiusKm: imported.radiusKm, startedAt: imported.startedAt)
        home.id = imported.id
        home.endedAt = imported.endedAt
        home.locality = imported.locality
        home.administrativeArea = imported.administrativeArea
        home.country = imported.country
        home.isoCountryCode = imported.isoCountryCode
        return home
    }

    static func makeRoutinePlace(_ imported: ImportedRoutinePlace) -> RoutinePlace {
        let place = RoutinePlace(
            label: imported.label,
            latitude: imported.latitude, longitude: imported.longitude,
            radiusMeters: imported.radiusMeters,
            startedAt: imported.startedAt)
        place.id = imported.id
        place.isActive = imported.isActive
        place.endedAt = imported.endedAt
        return place
    }

    /// An override row with the record's kind as stored, known or not.
    static func makeOverride(_ imported: ImportedOverride) -> HomeAreaOverride {
        let row = HomeAreaOverride(
            kind: .include,
            centerLatitude: imported.centerLatitude,
            centerLongitude: imported.centerLongitude,
            radiusKm: imported.radiusKm,
            homeID: imported.homeID,
            sourceTripName: imported.sourceTripName)
        row.kindRaw = imported.kindRaw
        row.id = imported.id
        row.createdAt = imported.createdAt
        return row
    }

    static func makeVisit(_ imported: ImportedVisit) -> Visit {
        Visit(
            id: imported.id,
            arrivalDate: imported.arrivalDate,
            departureDate: imported.departureDate,
            latitude: imported.latitude,
            longitude: imported.longitude,
            horizontalAccuracy: imported.horizontalAccuracy,
            receivedAt: imported.receivedAt,
            stayID: imported.stayID,
            // A pending Visit stays pending, so the next clustering
            // pass turns it into the stay or interval it owes.
            isProcessed: imported.isProcessed)
    }

    static func makeHiddenPhoto(_ choice: ImportedPhotoChoice) -> HiddenPhoto {
        let row = HiddenPhoto(localIdentifier: choice.localIdentifier, tripID: choice.tripID)
        row.id = choice.id
        row.cloudIdentifier = choice.cloudIdentifier
        row.hiddenAt = choice.chosenAt
        return row
    }

    static func makePinnedPhoto(_ choice: ImportedPhotoChoice) -> PinnedPhoto {
        let row = PinnedPhoto(localIdentifier: choice.localIdentifier, tripID: choice.tripID)
        row.id = choice.id
        row.cloudIdentifier = choice.cloudIdentifier
        row.pinnedAt = choice.chosenAt
        return row
    }

    static func makeYearWrapped(_ record: ExportYearWrappedSnapshot) -> YearWrapped {
        let row = YearWrapped(year: record.year)
        row.id = record.id
        applyWrappedContent(record, to: row)
        return row
    }

    static func makePlannedTrip(_ record: ExportPlannedTripSnapshot) -> PlannedTrip {
        let row = PlannedTrip(
            eventExternalIdentifier: record.eventExternalIdentifier,
            eventLocalIdentifier: record.eventLocalIdentifier,
            title: record.title,
            startDate: record.startDate, endDate: record.endDate,
            isAllDay: record.isAllDay, locationText: record.locationText)
        row.id = record.id
        row.resolvedLatitude = record.resolvedLatitude
        row.resolvedLongitude = record.resolvedLongitude
        row.resolvedLocality = record.resolvedLocality
        row.resolvedCountry = record.resolvedCountry
        row.resolvedISOCountryCode = record.resolvedISOCountryCode
        row.distanceFromHomeKm = record.distanceFromHomeKm
        row.confidenceRaw = record.confidenceRaw
        row.signalsRaw = record.signalsRaw
        row.statusRaw = record.statusRaw
        row.matchedTripID = record.matchedTripID
        row.forecastWeatherData = record.forecastWeatherData
        row.createdAt = record.createdAt
        row.lastSeenAt = record.lastSeenAt
        return row
    }

    static func makePhotoImportState(_ record: ExportPhotoImportStateSnapshot) -> PhotoImportState {
        let row = PhotoImportState(originDeviceID: record.originDeviceID)
        row.id = record.id
        row.startedAt = record.startedAt
        row.completedAt = record.completedAt
        row.statusRaw = record.statusRaw
        row.totalAssetCount = record.totalAssetCount
        row.processedAssetCount = record.processedAssetCount
        row.acceptedPingCount = record.acceptedPingCount
        row.watermarkCreationDate = record.watermarkCreationDate
        row.watermarkLocalIdentifier = record.watermarkLocalIdentifier
        row.lastError = record.lastError
        row.lastUpdated = record.lastUpdated
        row.cancelRequested = record.cancelRequested
        return row
    }

    static func makeHexVisit(_ cell: ExportHexVisitSnapshot) -> HexVisit {
        let row = HexVisit(
            h3Index: cell.h3Index, firstVisited: cell.firstVisited,
            centerLatitude: cell.centerLatitude, centerLongitude: cell.centerLongitude)
        row.id = cell.id
        row.lastVisited = cell.lastVisited
        row.visitCount = cell.visitCount
        row.locality = cell.locality
        row.country = cell.country
        row.isoCountryCode = cell.isoCountryCode
        return row
    }

    static func makePing(_ ping: ExportPingSnapshot) -> LocationPing {
        let row = LocationPing(
            timestamp: ping.timestamp,
            latitude: ping.latitude, longitude: ping.longitude,
            horizontalAccuracy: ping.horizontalAccuracy,
            h3IndexRes6: ping.h3IndexRes6,
            altitude: ping.altitude,
            verticalAccuracy: ping.verticalAccuracy)
        row.id = ping.id
        row.locality = ping.locality
        row.subLocality = ping.subLocality
        row.administrativeArea = ping.administrativeArea
        row.country = ping.country
        row.isoCountryCode = ping.isoCountryCode
        row.isGeocoded = ping.isGeocoded
        row.isProcessed = ping.isProcessed
        row.sourceRaw = ping.sourceRaw
        return row
    }
}
