//
//  LegacyV15Builder.swift
//  TravelLog
//
//  Writes the released store's rows (the V21 post-manifest) as a v15
//  backup: the pre-update backup the user can keep, and the document the
//  strict import (`ImportPolicy.migration`) fills staging from. Plan 1.5:
//
//  1. global UUID resolution and 2. natural keys (`MigrationDuplicates`),
//  3. main's exporter mapping (7b10e9e) on the de-duplicated rows: trip
//     twins collapsed, `BackupLocalizedTitle.selected` per trip, ordered
//     stays, the tripless travel/home partition, every section's order and
//     pings by timestamp then id, through `TripDataExporter.writeContents`.
//
//  Every row stages 1-3 leave out comes back as a `MigrationArchiveRecord`.
//  Pure apart from writing the file. Ships in the migration release only.
//

import Foundation

nonisolated enum LegacyV15Builder {
    static let fileName = "TravelLog-pre-update.travellog"

    struct Result: Sendable {
        /// v15 entries written per entity.
        var entries: [BackupEntity: Int] = [:]
        /// Every post-manifest row stages 1-3 left out, in full.
        var archive: [MigrationArchiveRecord] = []
        /// Stage-1 losing rows per entity.
        var duplicates: [BackupEntity: Int] = [:]
    }

    /// The gzip document at `url`, replaced atomically (a hidden partial,
    /// fsynced and renamed), protected until first unlock.
    static func write(post: LegacyManifest, extras: BackupExtras, to url: URL) throws(MigrationCheckError) -> Result {
        do {
            var result = Result()
            try MigrationFiles.replace(url) { partial in
                guard FileManager.default.createFile(
                    atPath: partial.path, contents: nil,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                result = try build(post: post, extras: extras, into: BackupGzipFileSink(path: partial.path))
            }
            return result
        } catch {
            throw MigrationCheckError(error)
        }
    }

    /// The same document into any sink (an in-memory `BackupDataSink` for
    /// tests). The sink is closed at the end.
    static func build(post: LegacyManifest, extras: BackupExtras, into sink: any BackupSink) throws(MigrationCheckError) -> Result {
        do {
            var work = Build(post: post)
            return try work.run(extras: extras, sink: sink)
        } catch {
            throw MigrationCheckError(error)
        }
    }

    // MARK: - The build

    private struct Build {
        let post: LegacyManifest
        var result = Result()

        init(post: LegacyManifest) { self.post = post }

        private mutating func archive(_ records: [MigrationArchiveRecord]) {
            for record in records where record.reason == .duplicateUUID {
                result.duplicates[record.entity, default: 0] += 1
            }
            result.archive.append(contentsOf: records)
        }

        private mutating func resolved(_ entity: BackupEntity) throws -> [LegacyManifest.Row] {
            let resolution = try MigrationDuplicates.resolveUUIDs(post.rows(of: entity), entity: entity)
            archive(resolution.archived)
            return resolution.winners
        }

        mutating func run(extras: BackupExtras, sink: any BackupSink) throws -> Result {
            // Stage 1, every entity but Trip (its twins need their stays).
            let stays = try resolved(.stay).map { row in (row, try Rows.stay(LegacyRowReader(.stay, row))) }
            let variants = try resolved(.tripTitleVariant).map { row in
                (row, try Rows.titleVariant(LegacyRowReader(.tripTitleVariant, row)))
            }
            var layer = ExportSnapshotter.HomeAreaExport()
            layer.homes = try resolved(.home).map { try Rows.home(LegacyRowReader(.home, $0)) }
                .sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
            let temporaryHomes = try MigrationDuplicates.resolveTemporaryHomes(post.rows(of: .temporaryHome))
            archive(temporaryHomes.archived)
            let temporaryHomeSnapshots = try temporaryHomes.winners.map {
                try Rows.temporaryHome(LegacyRowReader(.temporaryHome, $0.row), keptTripIDs: $0.keptTripIDs)
            }.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
            layer.temporaryHomes = temporaryHomeSnapshots.filter { $0.removedAt == nil }
            layer.removedTemporaryHomes = temporaryHomeSnapshots.filter { $0.removedAt != nil }
            layer.routinePlaces = try resolved(.routinePlace).map { try Rows.routinePlace(LegacyRowReader(.routinePlace, $0)) }
                .sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
            layer.overrides = try resolved(.homeAreaOverride).map { try Rows.override(LegacyRowReader(.homeAreaOverride, $0)) }
                .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
            layer.visits = try resolved(.visit).map { try Rows.visit(LegacyRowReader(.visit, $0)) }
                .sorted { ($0.arrivalDate, $0.id.uuidString) < ($1.arrivalDate, $1.id.uuidString) }
            layer.hiddenPhotos = Rows.sortedPhotoChoices(try resolved(.hiddenPhoto).map {
                try Rows.photoChoice(LegacyRowReader(.hiddenPhoto, $0), chosenAt: "hiddenAt")
            })
            layer.pinnedPhotos = Rows.sortedPhotoChoices(try resolved(.pinnedPhoto).map {
                try Rows.photoChoice(LegacyRowReader(.pinnedPhoto, $0), chosenAt: "pinnedAt")
            })
            layer.plannedTrips = try resolved(.plannedTrip).map { try Rows.plannedTrip(LegacyRowReader(.plannedTrip, $0)) }
                .sorted { ($0.startDate, $0.id.uuidString) < ($1.startDate, $1.id.uuidString) }
            layer.photoImportStates = try resolved(.photoImportState)
                .map { try Rows.photoImportState(LegacyRowReader(.photoImportState, $0)) }
                .sorted { $0.id.uuidString < $1.id.uuidString }

            // Stage 2.
            let hexRows = try post.rows(of: .hexVisit).map { row in
                (pk: row.pk, row: row, snapshot: try Rows.hexVisit(LegacyRowReader(.hexVisit, row)))
            }
            let hex = MigrationDuplicates.mergeHexVisits(hexRows)
            archive(hex.archived)
            layer.hexVisits = hex.entries.sorted { ($0.h3Index, $0.id.uuidString) < ($1.h3Index, $1.id.uuidString) }
            let yearRows = try post.rows(of: .yearWrapped).map { row in
                (pk: row.pk, row: row, snapshot: try Rows.yearWrapped(LegacyRowReader(.yearWrapped, row)))
            }
            let years = MigrationDuplicates.mergeYearWrapped(yearRows)
            archive(years.archived)
            layer.yearWrapped = years.entries.sorted {
                ($0.year, $0.generatedAt, $0.id.uuidString) < ($1.year, $1.generatedAt, $1.id.uuidString)
            }

            // Trips: their own stays and variants per physical row, then
            // main's twin collapse in export order (newest first).
            let tripRows = try post.rows(of: .trip)
            let tripPKs = Set(tripRows.map(\.pk))
            var staysByTrip: [Int64: [ExportStaySnapshot]] = [:]
            var tripless: [ExportStaySnapshot] = []
            for (row, stay) in stays {
                if let parent = try LegacyRowReader(.stay, row).referenceOrNil("trip") {
                    guard tripPKs.contains(parent.pk) else { throw MigrationCheckError.malformedRow(entity: "Stay", attribute: "trip") }
                    staysByTrip[parent.pk, default: []].append(stay)
                } else {
                    tripless.append(stay)
                }
            }
            var variantsByTrip: [Int64: [(pk: Int64, title: BackupLocalizedTitle)]] = [:]
            var variantRowsByPK: [Int64: LegacyManifest.Row] = [:]
            for (row, variant) in variants {
                variantRowsByPK[row.pk] = row
                if let parent = try LegacyRowReader(.tripTitleVariant, row).referenceOrNil("trip") {
                    guard tripPKs.contains(parent.pk) else {
                        throw MigrationCheckError.malformedRow(entity: "TripTitleVariant", attribute: "trip")
                    }
                    variantsByTrip[parent.pk, default: []].append((row.pk, variant))
                } else {
                    // Main exports titles only through their trip.
                    archive([MigrationArchiveRecord(
                        entity: .tripTitleVariant, row: row, reason: .unselectedTitleVariant, winnerPK: nil)])
                }
            }
            var candidates: [(row: LegacyManifest.Row, candidate: MigrationDuplicates.TripCandidate)] = []
            for row in tripRows {
                var snapshot = try Rows.trip(LegacyRowReader(.trip, row))
                snapshot.stays = Rows.orderedStays(staysByTrip[row.pk] ?? [])
                let own = variantsByTrip[row.pk] ?? []
                candidates.append((row, MigrationDuplicates.TripCandidate(
                    pk: row.pk, snapshot: snapshot, variants: own.map(\.title))))
            }
            candidates.sort { a, b in
                let (x, y) = (Rows.sortKey(a.candidate.snapshot.startDate), Rows.sortKey(b.candidate.snapshot.startDate))
                return x != y ? x > y : a.row.pk < b.row.pk
            }
            let tripRowsByPK = Dictionary(uniqueKeysWithValues: tripRows.map { ($0.pk, $0) })
            var summary: UnionSummary?
            let homes = layer.homes, liveTemporaryHomes = layer.temporaryHomes
            let allStays = stays.map(\.1)
            let collapsed = try MigrationDuplicates.collapsingTripTwins(candidates.map(\.candidate)) { entry in
                if summary == nil {
                    summary = UnionSummary(homes: homes, temporaryHomes: liveTemporaryHomes, stays: allStays)
                }
                return try summary!.destinationSummary(of: entry)
            }
            var trips: [ExportTripSnapshot] = []
            for entry in collapsed {
                var snapshot = entry.snapshot
                archive(entry.pks.filter { $0 != entry.winnerPK }.map {
                    MigrationArchiveRecord(entity: .trip, row: tripRowsByPK[$0]!, reason: .duplicateUUID, winnerPK: entry.winnerPK)
                })
                snapshot.localizedTitles = entry.hasWholeTwin
                    ? BackupLocalizedTitle.selected(
                        entry.variants, canonicalTitle: snapshot.aiGeneratedTitle,
                        sourceRevision: snapshot.titleSourceRevision)
                    : []
                let kept = Set(snapshot.localizedTitles.map(\.id))
                for pk in entry.pks {
                    for variant in variantsByTrip[pk] ?? [] where !kept.contains(variant.title.id) {
                        archive([MigrationArchiveRecord(
                            entity: .tripTitleVariant, row: variantRowsByPK[variant.pk]!,
                            reason: .unselectedTitleVariant, winnerPK: nil)])
                    }
                }
                trips.append(snapshot)
            }
            let home = StayCategory.home.rawValue, routine = StayCategory.routine.rawValue
            layer.unassignedStays = Rows.byStart(tripless.filter { $0.categoryRaw != home && $0.categoryRaw != routine })
            layer.homeStays = Rows.byStart(tripless.filter { $0.categoryRaw == home || $0.categoryRaw == routine })

            result.entries[.trip] = trips.count
            result.entries[.stay] = trips.reduce(0) { $0 + $1.stays.count } + tripless.count
            result.entries[.tripTitleVariant] = trips.reduce(0) { $0 + $1.localizedTitles.count }
            result.entries[.home] = layer.homes.count
            result.entries[.temporaryHome] = temporaryHomeSnapshots.count
            result.entries[.routinePlace] = layer.routinePlaces.count
            result.entries[.homeAreaOverride] = layer.overrides.count
            result.entries[.visit] = layer.visits.count
            result.entries[.hiddenPhoto] = layer.hiddenPhotos.count
            result.entries[.pinnedPhoto] = layer.pinnedPhotos.count
            result.entries[.yearWrapped] = layer.yearWrapped.count
            result.entries[.plannedTrip] = layer.plannedTrips.count
            result.entries[.photoImportState] = layer.photoImportStates.count
            result.entries[.hexVisit] = layer.hexVisits.count

            let pings = try resolvedPings()
            result.entries[.locationPing] = pings.count

            let writer = BackupJSONWriter(sink: sink)
            try TripDataExporter.writeContents(BackupContents(trips: trips, layer: layer, extras: extras), to: writer)
            try writer.array("pings", pings)
            try writer.finish()
            return result
        }

        /// Stage 1 for pings, streamed: rows come in ascending `_pk`, so the
        /// first row of an id is its winner. Losing rows are read again only
        /// when there are any. Sorted by timestamp, then id.
        private mutating func resolvedPings() throws -> [ExportPingSnapshot] {
            var pings: [ExportPingSnapshot] = []
            pings.reserveCapacity(post.entity(.locationPing)?.rowCount ?? 0)
            var winnerByID: [UUID: Int64] = [:]
            var losers: [Int64: Int64] = [:]
            try post.forEachRow(of: .locationPing) { row in
                let ping = try Rows.ping(LegacyRowReader(.locationPing, row))
                if let winner = winnerByID[ping.id] {
                    losers[row.pk] = winner
                } else {
                    winnerByID[ping.id] = row.pk
                    pings.append(ping)
                }
            }
            if !losers.isEmpty {
                var records: [MigrationArchiveRecord] = []
                try post.forEachRow(of: .locationPing) { row in
                    if let winner = losers[row.pk] {
                        records.append(MigrationArchiveRecord(
                            entity: .locationPing, row: row, reason: .duplicateUUID, winnerPK: winner))
                    }
                }
                archive(records)
            }
            return pings.sorted { a, b in
                let (x, y) = (Rows.sortKey(a.timestamp), Rows.sortKey(b.timestamp))
                return x != y ? x < y : a.id.uuidString < b.id.uuidString
            }
        }
    }

    // MARK: - Merged trips' destination summary

    /// Main's `TripDataExporter.unionDestinationSummary`: the names
    /// `Trip.recomputeSummary` derives for a merged entry's destination stays
    /// against the Homes, here the stage-1 winners. The home-place index is
    /// built from the rows the way `HomePlaceIndex` reads a store and pinned
    /// for the call, so no store is read.
    struct UnionSummary {
        private let snapshot: TripTitleStore.HomePlaceIndex.Snapshot
        private let context: ModelContext

        init(homes: [ExportHomeSnapshot], temporaryHomes: [ExportTemporaryHomeSnapshot], stays: [ExportStaySnapshot]) {
            snapshot = Self.homePlaceSnapshot(homes: homes, temporaryHomes: temporaryHomes, stays: stays)
            // Never attached: the pinned snapshot answers every read.
            context = ModelContext(ModelContainer(
                detachedFor: Schema(StoreModelTypes.all),
                configuration: ModelConfiguration(url: URL(filePath: "/dev/null/legacy-v15-builder.sqlite"))))
        }

        func destinationSummary(of entry: ExportTripSnapshot) throws -> String {
            let destinationRaw = StayCategory.destination.rawValue
            let destinations = entry.stays
                .filter { $0.categoryRaw == destinationRaw }
                .map { TripDataImporter.makeStay($0, h3Index: $0.h3IndexRes6) }
            let names = TripTitleStore.HomePlaceIndex.$pinned.withValue(snapshot) {
                Trip.summaryNames(of: destinations, tripStart: entry.startDate, tripEnd: entry.endDate, in: context)
            }
            guard names.homePlacesRead else { throw TripTitleStore.HomePlaceNamesUnreadable() }
            return names.list.joined(separator: ", ")
        }

        /// `HomePlaceIndex.fetch` on rows: every home stay's place group
        /// name (a temporary home's own stays under its era instead), every
        /// Home with a locality, every live temporary home's names.
        static func homePlaceSnapshot(
            homes: [ExportHomeSnapshot], temporaryHomes: [ExportTemporaryHomeSnapshot], stays: [ExportStaySnapshot]
        ) -> TripTitleStore.HomePlaceIndex.Snapshot {
            struct HomePlace: Hashable { let name: String; let iso: String? }
            let live = temporaryHomes.filter { $0.removedAt == nil }
                .sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
            let liveIDs = Set(live.map(\.id))
            var homeStays: [(time: Date, name: String, iso: String?)] = []
            var temporaryNames: [UUID: Set<HomePlace>] = [:]
            for stay in stays where stay.categoryRaw == StayCategory.home.rawValue {
                guard let name = TripTitleStore.normalized(stay.metroName)
                        ?? TripTitleStore.normalized(stay.islandName)
                        ?? TripTitleStore.normalized(stay.locality) else { continue }
                switch HomeAnchors.recordedOwner(temporaryHomeID: stay.temporaryHomeID, knownTemporaryHomeIDs: liveIDs) {
                case .realHome:
                    homeStays.append((stay.startTime, TripTitleStore.normalizedPlaceName(name), stay.isoCountryCode))
                case .temporary(let id):
                    temporaryNames[id, default: []].insert(
                        HomePlace(name: TripTitleStore.normalizedPlaceName(name), iso: stay.isoCountryCode))
                case .unresolved:
                    continue
                }
            }
            homeStays.removeAll { $0.time.timeIntervalSinceReferenceDate.isNaN }
            homeStays.sort { $0.time < $1.time }
            let homeEras = homes.compactMap { home -> (name: String, iso: String?, start: Date, end: Date?)? in
                guard let locality = home.locality else { return nil }
                return (TripTitleStore.normalizedPlaceName(locality), home.isoCountryCode, home.startedAt, home.endedAt)
            }
            var temporaryEras: [(name: String, iso: String?, start: Date, end: Date?)] = []
            for home in live {
                var places = temporaryNames[home.id] ?? []
                if let locality = home.locality {
                    places.insert(HomePlace(name: TripTitleStore.normalizedPlaceName(locality), iso: home.isoCountryCode))
                }
                for place in places.sorted(by: { ($0.name, $0.iso ?? "") < ($1.name, $1.iso ?? "") }) {
                    temporaryEras.append((place.name, place.iso, home.startedAt, home.endedAt))
                }
            }
            return TripTitleStore.HomePlaceIndex.Snapshot(
                fetchedAt: .now, stays: homeStays, homes: homeEras, temporaryHomes: temporaryEras)
        }
    }

    // MARK: - Rows to v15 records

    /// Each V21 row as main's exporter snapshots its model: every attribute.
    enum Rows {
        /// A date's sort key: NaN first, so a sort stays a strict order.
        static func sortKey(_ date: Date) -> Double {
            let value = date.timeIntervalSinceReferenceDate
            return value.isNaN ? -.infinity : value
        }

        /// `Trip.orderedStays`: order in trip (nil as 0), start, id.
        static func orderedStays(_ stays: [ExportStaySnapshot]) -> [ExportStaySnapshot] {
            guard stays.count > 1 else { return stays }
            return stays.sorted { a, b in
                let (orderA, orderB) = (a.orderInTrip ?? 0, b.orderInTrip ?? 0)
                if orderA != orderB { return orderA < orderB }
                if a.startTime != b.startTime { return a.startTime < b.startTime }
                return a.id.uuidString < b.id.uuidString
            }
        }

        static func byStart(_ stays: [ExportStaySnapshot]) -> [ExportStaySnapshot] {
            stays.sorted { ($0.startTime, $0.id.uuidString) < ($1.startTime, $1.id.uuidString) }
        }

        static func sortedPhotoChoices(_ choices: [ExportPhotoChoiceSnapshot]) -> [ExportPhotoChoiceSnapshot] {
            choices.sorted {
                ($0.tripID.uuidString, $0.chosenAt, $0.localIdentifier, $0.cloudIdentifier ?? "", $0.id.uuidString)
                    < ($1.tripID.uuidString, $1.chosenAt, $1.localIdentifier, $1.cloudIdentifier ?? "", $1.id.uuidString)
            }
        }

        static func trip(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportTripSnapshot {
            ExportTripSnapshot(
                id: try r.uuid("id"), startDate: try r.date("startDate"), endDate: try r.dateOrNil("endDate"),
                isComplete: try r.bool("isComplete"), customName: try r.stringOrNil("customName"),
                destinationSummary: try r.string("destinationSummary"), countryCodes: try r.string("countryCodes"),
                aiGeneratedTitle: try r.stringOrNil("aiGeneratedTitle"),
                titleSourceRevision: try r.uuidOrNil("titleSourceRevision"),
                aiGeneratedSummary: try r.stringOrNil("aiGeneratedSummary"),
                summaryGeneratedAt: try r.dateOrNil("summaryGeneratedAt"),
                summaryGenerationVersion: try r.intOrNil("summaryGenerationVersion"),
                summarySourceRaw: try r.stringOrNil("summarySourceRaw"),
                classifiedByAI: try r.bool("classifiedByAI"), userEdited: try r.bool("userEdited"),
                keptByTemporaryHome: try r.bool("keptByTemporaryHome"), sourceRaw: try r.string("sourceRaw"))
        }

        static func stay(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportStaySnapshot {
            ExportStaySnapshot(
                id: try r.uuid("id"), startTime: try r.date("startTime"), endTime: try r.date("endTime"),
                durationMinutes: try r.int("durationMinutes"),
                centroidLatitude: try r.double("centroidLatitude"), centroidLongitude: try r.double("centroidLongitude"),
                locality: try r.stringOrNil("locality"), administrativeArea: try r.stringOrNil("administrativeArea"),
                country: try r.stringOrNil("country"), isoCountryCode: try r.stringOrNil("isoCountryCode"),
                subLocality: try r.stringOrNil("subLocality"), metroName: try r.stringOrNil("metroName"),
                islandName: try r.stringOrNil("islandName"), weatherData: try r.dataOrNil("weatherData"),
                avgTemperatureC: try r.doubleOrNil("avgTemperatureC"),
                weatherConditionRaw: try r.stringOrNil("weatherConditionRaw"),
                precipitationMm: try r.doubleOrNil("precipitationMm"), dayKey: try r.dateOrNil("dayKey"),
                transitFromPreviousRaw: try r.stringOrNil("transitFromPreviousRaw"),
                distanceFromPreviousKm: try r.doubleOrNil("distanceFromPreviousKm"),
                stepsWalked: try r.intOrNil("stepsWalked"), isAirport: try r.bool("isAirport"),
                h3IndexRes6: try r.string("h3IndexRes6"), pingCount: try r.int("pingCount"),
                distanceFromHomeKm: try r.double("distanceFromHomeKm"), categoryRaw: try r.string("categoryRaw"),
                userOverridden: try r.bool("userOverridden"), temporaryHomeID: try r.uuidOrNil("temporaryHomeID"),
                temporaryHomeRevision: try r.intOrNil("temporaryHomeRevision"),
                continuesPreviousTrip: try r.bool("continuesPreviousTrip"), orderInTrip: try r.intOrNil("orderInTrip"),
                pingIDsString: try r.string("pingIDsString"), sourceRaw: try r.string("sourceRaw"),
                timeZoneIdentifier: try r.stringOrNil("timeZoneIdentifier"))
        }

        static func titleVariant(_ r: LegacyRowReader) throws(MigrationCheckError) -> BackupLocalizedTitle {
            BackupLocalizedTitle(
                id: try r.uuid("id"), languageTag: try r.string("languageTag"), title: try r.string("title"),
                sourceTitle: try r.string("sourceTitle"), generationVersion: try r.int("generationVersion"),
                updatedAt: try r.date("updatedAt"), sourceRevision: try r.uuidOrNil("sourceRevision"))
        }

        static func home(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportHomeSnapshot {
            ExportHomeSnapshot(
                id: try r.uuid("id"), label: try r.string("label"),
                latitude: try r.double("latitude"), longitude: try r.double("longitude"),
                radiusKm: try r.double("radiusKm"), locality: try r.stringOrNil("locality"),
                administrativeArea: try r.stringOrNil("administrativeArea"), country: try r.stringOrNil("country"),
                isoCountryCode: try r.stringOrNil("isoCountryCode"),
                startedAt: try r.date("startedAt"), endedAt: try r.dateOrNil("endedAt"))
        }

        static func temporaryHome(_ r: LegacyRowReader, keptTripIDs: Set<UUID>) throws(MigrationCheckError) -> ExportTemporaryHomeSnapshot {
            ExportTemporaryHomeSnapshot(
                id: try r.uuid("id"), label: try r.string("label"),
                latitude: try r.double("latitude"), longitude: try r.double("longitude"),
                radiusKm: try r.double("radiusKm"), locality: try r.stringOrNil("locality"),
                administrativeArea: try r.stringOrNil("administrativeArea"), country: try r.stringOrNil("country"),
                isoCountryCode: try r.stringOrNil("isoCountryCode"),
                startedAt: try r.date("startedAt"), endedAt: try r.dateOrNil("endedAt"),
                timeZoneIdentifier: try r.stringOrNil("timeZoneIdentifier"),
                createdAt: try r.date("createdAt"), modifiedAt: try r.date("modifiedAt"),
                removedAt: try r.dateOrNil("removedAt"), coverageRevision: try r.int("coverageRevision"),
                keptTripIDs: keptTripIDs.sorted { $0.uuidString < $1.uuidString })
        }

        static func routinePlace(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportRoutinePlaceSnapshot {
            ExportRoutinePlaceSnapshot(
                id: try r.uuid("id"), label: try r.string("label"),
                latitude: try r.double("latitude"), longitude: try r.double("longitude"),
                radiusMeters: try r.double("radiusMeters"), isActive: try r.bool("isActive"),
                startedAt: try r.date("startedAt"), endedAt: try r.dateOrNil("endedAt"))
        }

        static func override(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportOverrideSnapshot {
            ExportOverrideSnapshot(
                id: try r.uuid("id"), kindRaw: try r.string("kindRaw"),
                centerLatitude: try r.double("centerLatitude"), centerLongitude: try r.double("centerLongitude"),
                radiusKm: try r.double("radiusKm"), homeID: try r.uuidOrNil("homeID"),
                sourceTripName: try r.stringOrNil("sourceTripName"), createdAt: try r.date("createdAt"))
        }

        static func visit(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportVisitSnapshot {
            ExportVisitSnapshot(
                id: try r.uuid("id"), stayID: try r.uuidOrNil("stayID"),
                arrivalDate: try r.date("arrivalDate"), departureDate: try r.dateOrNil("departureDate"),
                latitude: try r.double("latitude"), longitude: try r.double("longitude"),
                horizontalAccuracy: try r.double("horizontalAccuracy"), receivedAt: try r.date("receivedAt"),
                isProcessed: try r.bool("isProcessed"))
        }

        static func photoChoice(_ r: LegacyRowReader, chosenAt: String) throws(MigrationCheckError) -> ExportPhotoChoiceSnapshot {
            ExportPhotoChoiceSnapshot(
                id: try r.uuid("id"), tripID: try r.uuid("tripID"), localIdentifier: try r.string("localIdentifier"),
                cloudIdentifier: try r.stringOrNil("cloudIdentifier"), chosenAt: try r.date(chosenAt))
        }

        static func yearWrapped(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportYearWrappedSnapshot {
            ExportYearWrappedSnapshot(
                id: try r.uuid("id"), year: try r.int("year"), generatedAt: try r.date("generatedAt"),
                viewedAt: try r.dateOrNil("viewedAt"), statsData: try r.dataOrNil("statsData"),
                yearNarrative: try r.stringOrNil("yearNarrative"),
                yearNarrativeSourceRaw: try r.stringOrNil("yearNarrativeSourceRaw"),
                weatherCoverage: try r.double("weatherCoverage"), transitCoverage: try r.double("transitCoverage"))
        }

        static func plannedTrip(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportPlannedTripSnapshot {
            ExportPlannedTripSnapshot(
                id: try r.uuid("id"), eventExternalIdentifier: try r.stringOrNil("eventExternalIdentifier"),
                eventLocalIdentifier: try r.string("eventLocalIdentifier"), title: try r.string("title"),
                startDate: try r.date("startDate"), endDate: try r.date("endDate"), isAllDay: try r.bool("isAllDay"),
                locationText: try r.stringOrNil("locationText"),
                resolvedLatitude: try r.doubleOrNil("resolvedLatitude"),
                resolvedLongitude: try r.doubleOrNil("resolvedLongitude"),
                resolvedLocality: try r.stringOrNil("resolvedLocality"),
                resolvedCountry: try r.stringOrNil("resolvedCountry"),
                resolvedISOCountryCode: try r.stringOrNil("resolvedISOCountryCode"),
                distanceFromHomeKm: try r.doubleOrNil("distanceFromHomeKm"),
                confidenceRaw: try r.string("confidenceRaw"), signalsRaw: try r.string("signalsRaw"),
                statusRaw: try r.string("statusRaw"), matchedTripID: try r.uuidOrNil("matchedTripID"),
                forecastWeatherData: try r.dataOrNil("forecastWeatherData"),
                createdAt: try r.date("createdAt"), lastSeenAt: try r.date("lastSeenAt"))
        }

        static func photoImportState(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportPhotoImportStateSnapshot {
            ExportPhotoImportStateSnapshot(
                id: try r.uuid("id"), startedAt: try r.date("startedAt"), completedAt: try r.dateOrNil("completedAt"),
                statusRaw: try r.string("statusRaw"), totalAssetCount: try r.int("totalAssetCount"),
                processedAssetCount: try r.int("processedAssetCount"),
                acceptedPingCount: try r.int("acceptedPingCount"),
                watermarkCreationDate: try r.dateOrNil("watermarkCreationDate"),
                watermarkLocalIdentifier: try r.stringOrNil("watermarkLocalIdentifier"),
                lastError: try r.stringOrNil("lastError"), lastUpdated: try r.date("lastUpdated"),
                cancelRequested: try r.bool("cancelRequested"), originDeviceID: try r.string("originDeviceID"))
        }

        static func hexVisit(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportHexVisitSnapshot {
            ExportHexVisitSnapshot(
                id: try r.uuid("id"), h3Index: try r.string("h3Index"),
                firstVisited: try r.date("firstVisited"), lastVisited: try r.date("lastVisited"),
                visitCount: try r.int("visitCount"), locality: try r.stringOrNil("locality"),
                country: try r.stringOrNil("country"), isoCountryCode: try r.stringOrNil("isoCountryCode"),
                centerLatitude: try r.double("centerLatitude"), centerLongitude: try r.double("centerLongitude"))
        }

        static func ping(_ r: LegacyRowReader) throws(MigrationCheckError) -> ExportPingSnapshot {
            ExportPingSnapshot(
                id: try r.uuid("id"), timestamp: try r.date("timestamp"),
                latitude: try r.double("latitude"), longitude: try r.double("longitude"),
                horizontalAccuracy: try r.double("horizontalAccuracy"), altitude: try r.doubleOrNil("altitude"),
                verticalAccuracy: try r.doubleOrNil("verticalAccuracy"), h3IndexRes6: try r.string("h3IndexRes6"),
                locality: try r.stringOrNil("locality"), subLocality: try r.stringOrNil("subLocality"),
                administrativeArea: try r.stringOrNil("administrativeArea"), country: try r.stringOrNil("country"),
                isoCountryCode: try r.stringOrNil("isoCountryCode"), isGeocoded: try r.bool("isGeocoded"),
                isProcessed: try r.bool("isProcessed"), sourceRaw: try r.string("sourceRaw"))
        }
    }
}
