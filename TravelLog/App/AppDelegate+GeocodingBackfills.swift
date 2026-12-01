//
//  AppDelegate+GeocodingBackfills.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//

import UIKit
import SwiftData
import BackgroundTasks
import UserNotifications
import WidgetKit
import CoreLocation
import CoreData
import os.log

extension AppDelegate {

    // MARK: - MapKit-fallback Stay locality backfill (May-2026)

    /// Completion key for filling unknown Stay localities through the rate-limited MapKit cache.
    /// `_v2`: older builds latched `_v1` even when offline, throttled or backed-off lookups left
    /// candidates unnamed, so every device reruns the pass once under the stricter accounting.
    nonisolated static let stayLocalityFallbackBackfillCompletedKey = "stayLocalityFallbackBackfillCompleted_v2"

    /// Run AFTER the country-name sweep so cleared localities are eligible for fallback.
    /// MapKitLocalityCache caps requests at 30 per 60 seconds and drops excess requests.
    /// Latch only when every candidate received a result or confirmed negative-cache verdict;
    /// rate-limit drops, throttles and transient failures leave completion unset for retry. Negative results expire after seven days.
    nonisolated static func runStayLocalityFallbackBackfillIfNeeded(
        modelContainer container: ModelContainer = AppDelegate.modelContainer,
        defaults: UserDefaults = .standard
    ) async {
        guard !defaults.bool(forKey: stayLocalityFallbackBackfillCompletedKey) else { return }

        let logger = Logger(subsystem: "com.travellog.app", category: "StayLocalityFallback")
        logger.info("Starting one-time MapKit-fallback stay locality backfill.")

        // Reset the drop counter before starting so we only count drops
        // that happen during this pass (any prior drops from natural
        // StayClusterer flow are irrelevant to this gate).
        _ = await MapKitLocalityCache.shared.consumeDropCount()

        let passStartedAt = Date.now
        let result = await backfillStayLocalityFallback(modelContainer: container, defaults: defaults)

        let drops = await MapKitLocalityCache.shared.consumeDropCount()
        // A candidate whose centroid moved to another cell while its lookup ran was answered for
        // the wrong place; the next launch re-snapshots it at the new centroid.
        if drops == 0 && result.deferred == 0 && !Task.isCancelled && result.saved
            && mayLatchOneShotBackfill(
                processedRows: backfillRowCount(Stay.self, in: container), passStartedAt: passStartedAt) {
            defaults.set(true, forKey: stayLocalityFallbackBackfillCompletedKey)
            logger.info("""
                MapKit-fallback stay locality backfill complete: \
                attempted \(result.attempted) stay(s), \
                filled \(result.filled). Gate set.
                """)
        } else {
            logger.info("""
                MapKit-fallback stay locality backfill partial: \
                attempted \(result.attempted), filled \(result.filled), \
                unresolved \(drops), moved \(result.deferred), cancelled \(Task.isCancelled), \
                saved \(result.saved). \
                Gate NOT set; will resume next launch.
                """)
        }
    }

    /// Value snapshot of a fallback candidate — crosses the gate boundary,
    /// so no `@Model` reference. The physical ID applies each UUID twin separately; the
    /// res-8 cell witnesses the centroid the answer was computed for.
    private struct StayLocalityCandidate: Sendable {
        let persistentID: PersistentIdentifier
        let latitude: Double
        let longitude: Double
    }

    /// One attempted candidate's outcome, applied inside a gate unit. `locality` is nil when the
    /// lookup produced no usable name; apply still witnesses the row so a moved centroid defers.
    private struct StayLocalityResolution: Sendable {
        let persistentID: PersistentIdentifier
        let cell: String
        let locality: String?
        let administrativeArea: String?
        let country: String?
        let isoCountryCode: String?
        let subLocality: String?
        let metroName: String?
        let islandName: String?
    }

    /// Snapshot candidates in a short gate unit, resolve each 25-stay chunk outside the gate,
    /// then apply/save in its own unit so queued SLC saves interleave with MapKit work.
    #if DEBUG
    /// Makes the candidate read fail so tests can pin that a failed read
    /// never reports a latchable pass.
    nonisolated(unsafe) static var failStayLocalityCandidateFetchForTesting = false
    nonisolated(unsafe) static var failStayLocalityApplyFetchForTesting = false
    /// Which apply lookup of the pass throws, so a test can stage one stay first.
    nonisolated(unsafe) static var failStayLocalityApplyFetchCallForTesting = 1
    nonisolated(unsafe) private static var stayLocalityApplyFetchCallCountForTesting = 0
    // Expose only the rollback state, never the gate-owned ModelContext.
    nonisolated(unsafe) static var stayLocalityApplyHasChangesAfterRollbackForTesting: Bool?
    #endif

    nonisolated static func backfillStayLocalityFallback(
        modelContainer: ModelContainer,
        defaults: UserDefaults = .standard
    ) async -> (attempted: Int, filled: Int, deferred: Int, saved: Bool) {
        let logger = Logger(subsystem: "com.travellog.app", category: "StayLocalityFallback")
        #if DEBUG
        stayLocalityApplyFetchCallCountForTesting = 0
        #endif

        // Delete All Data advances this floor: a centroid snapshotted before it is never looked up after it.
        let wipeFloor = StayClusterer.wipeFloor(in: defaults)
        // A failed read is not "no candidates": report an unsaved pass so
        // the one-shot key stays unset and the backfill retries next launch.
        let candidates: [StayLocalityCandidate]? = await PipelineGate.shared.runReturning(touching: []) {
            let context = ModelContext(modelContainer)
            let predicate = #Predicate<Stay> {
                $0.locality == nil && $0.country != nil
            }
            do {
                #if DEBUG
                if failStayLocalityCandidateFetchForTesting { throw CocoaError(.fileReadUnknown) }
                #endif
                return try context.fetch(FetchDescriptor<Stay>(predicate: predicate)).map {
                    StayLocalityCandidate(
                        persistentID: $0.persistentModelID,
                        latitude: $0.centroidLatitude,
                        longitude: $0.centroidLongitude)
                }
            } catch {
                logger.error("Stay locality candidate fetch failed: \(error.localizedDescription)")
                return nil
            }
        }
        guard let candidates else { return (attempted: 0, filled: 0, deferred: 0, saved: false) }

        var attempted = 0
        var filled = 0
        var deferred = 0
        // Latch the gate only when every save succeeds.
        var saved = true
        let chunkSize = 25
        var index = 0
        while index < candidates.count {
            // Prior chunks are durable; cancellation leaves partial progress available for retry.
            if Task.isCancelled {
                logger.info("Cancelled after attempting \(attempted)/\(candidates.count); filled \(filled).")
                return (attempted: attempted, filled: filled, deferred: deferred, saved: saved)
            }
            let chunk = candidates[index..<min(index + chunkSize, candidates.count)]
            index += chunkSize

            // Resolve the chunk with NO gate held.
            var resolutions: [StayLocalityResolution] = []
            var wiped = false
            for candidate in chunk {
                if Task.isCancelled { break }
                // Settings advances the floor before it clears the cache, so a generation read
                // before this check admits the lookup only if no clear followed.
                let generation = await MapKitLocalityCache.shared.generation
                guard StayClusterer.wipeFloor(in: defaults) == wipeFloor else {
                    wiped = true
                    break
                }
                attempted += 1
                let r = await GeocodeResolver.shared.resolveWithFallback(
                    latitude: candidate.latitude, longitude: candidate.longitude,
                    cacheGeneration: generation
                )
                // Country-name guard — shared definition: `Result.localityForStorage`
                // (nil both when there's no candidate and when the guard
                // fires; either way this stay stays locality-nil).
                resolutions.append(StayLocalityResolution(
                    persistentID: candidate.persistentID,
                    cell: MapKitLocalityCache.cellKey(
                        latitude: candidate.latitude, longitude: candidate.longitude),
                    locality: r?.localityForStorage,
                    administrativeArea: r?.administrativeArea,
                    country: r?.country,
                    isoCountryCode: r?.isoCountryCode,
                    subLocality: r?.subLocalityName,
                    metroName: r?.metroName,
                    islandName: r?.islandName
                ))
            }
            // The wiped rows are gone; unsaved keeps the key unset for whatever the store holds next.
            if wiped {
                logger.info("Delete All Data committed after attempting \(attempted)/\(candidates.count); stopped.")
                return (attempted: attempted, filled: filled, deferred: deferred, saved: false)
            }
            guard !resolutions.isEmpty else { continue }

            // Apply + save the chunk in one short gate unit. Re-fetches each physical row and
            // re-checks eligibility: another lane (clustering, geocode drain) may have filled,
            // moved or deleted the stay while we were outside the gate.
            let toApply = resolutions
            let outcome: (filled: Int, deferred: Int, saved: Bool) = await PipelineGate.shared.runReturning(touching: [.stay, .trip]) {
                let context = ModelContext(modelContainer)
                var applied = 0
                var moved = 0
                var titleSnapshots: [ObjectIdentifier: TripTitleStore.ParentSemanticSnapshot] = [:]
                for resolution in toApply {
                    let rowID = resolution.persistentID
                    var descriptor = FetchDescriptor<Stay>(
                        predicate: #Predicate { $0.persistentModelID == rowID })
                    descriptor.fetchLimit = 1
                    let stay: Stay
                    do {
                        #if DEBUG
                        if failStayLocalityApplyFetchForTesting {
                            stayLocalityApplyFetchCallCountForTesting += 1
                            if stayLocalityApplyFetchCallCountForTesting == failStayLocalityApplyFetchCallForTesting {
                                throw CocoaError(.fileReadUnknown)
                            }
                        }
                        #endif
                        guard let found = try context.fetch(descriptor).first else { continue }
                        stay = found
                    } catch {
                        context.rollback()
                        #if DEBUG
                        stayLocalityApplyHasChangesAfterRollbackForTesting = context.hasChanges
                        #endif
                        logger.error("Stay locality apply fetch failed: \(error.localizedDescription)")
                        return (filled: 0, deferred: 0, saved: false)
                    }
                    guard stay.locality == nil, stay.country != nil else { continue }
                    // The MapKit name is valid for the res-8 cell it was cached under; the
                    // offline fields below only fill values that are still missing.
                    guard MapKitLocalityCache.cellKey(
                        latitude: stay.centroidLatitude, longitude: stay.centroidLongitude
                    ) == resolution.cell else {
                        moved += 1
                        continue
                    }
                    guard let locality = resolution.locality else { continue }
                    if let trip = stay.trip {
                        let identity = ObjectIdentifier(trip)
                        if titleSnapshots[identity] == nil {
                            titleSnapshots[identity] =
                                TripTitleStore.ParentSemanticSnapshot(
                                    trip: trip,
                                    semantic: TripTitleStore.semanticSnapshot(
                                        for: trip))
                        }
                    }
                    stay.locality = locality
                    stay.administrativeArea = stay.administrativeArea ?? resolution.administrativeArea
                    stay.country = stay.country ?? resolution.country
                    stay.isoCountryCode = stay.isoCountryCode ?? resolution.isoCountryCode
                    stay.subLocality = stay.subLocality ?? resolution.subLocality
                    stay.metroName = stay.metroName ?? resolution.metroName
                    stay.islandName = stay.islandName ?? resolution.islandName
                    applied += 1
                }
                guard applied > 0 else { return (filled: 0, deferred: moved, saved: true) }
                do {
                    if try TripTitleStore.invalidateChangedParentTitles(
                        from: Array(titleSnapshots.values), in: context) > 0 {
                        Self.oweLocalizedTitleRefill()
                    }
                    try context.save()
                } catch {
                    context.rollback()
                    logger.error("Per-chunk save failed: \(error.localizedDescription)")
                    return (filled: 0, deferred: moved, saved: false)
                }
                return (filled: applied, deferred: moved, saved: true)
            }
            filled += outcome.filled
            deferred += outcome.deferred
            if !outcome.saved { saved = false }
        }
        return (attempted: attempted, filled: filled, deferred: deferred, saved: saved)
    }

    // MARK: - Offline-Geocoder Backfill (Stage 1 — no schema change)

    /// Completion key for re-geocoding saved rows with the current resolver data.
    /// Coalesce absent fields to preserve known values; clear a demoted island only when
    /// `Result.demotedIslandName` confirms the coordinate lies on an excluded landmass.
    /// A changed semantic snapshot invalidates titles and triggers summary recomputation.
    /// `_v11`: `_v10` passes applied every UUID twin's result to one physical row, leaving the
    /// others stale and giving a HexVisit another cell's country, so every device reruns once.
    /// `_v12`: names no longer carry the source's bracketed qualifier ("Osaka [Kyoto]" is
    /// Osaka, `GeocodeResolver.primaryPlaceName`), so stored names are re-resolved once.
    /// `_v13`: every row again. A `_v12` pass on a device that had latched `_v11` re-resolved
    /// only bracketed names, so pings named by their cell's centre across a border and
    /// two-core metro names stored before their fixes stayed wrong there.
    /// `_v14` (never released): cross-border metro parts GHS-FUA named after the core across the
    /// border are renamed in the bundled database (metro naming policy 1: San Diego is no longer
    /// "Tijuana").
    /// `_v15`: a stay's country comes from the country layer (OpenStreetMap borders) before the
    /// coarse admin-1 polygons, which put border towns such as El Paso in the neighbouring country,
    /// and a point takes its metro and locality from its own country (metro naming policy 2).
    /// Every row, home and temporary home is re-resolved once; a row that changes country drops
    /// the province, metro, locality and neighbourhood of the old one, and changed stays retitle
    /// their trips' generated titles. It also carries `_v14`'s renames, so a device that latched
    /// a development build's `_v14` runs once more.
    /// `_v16`: a locality must lie in the stay's own country (a stay across a border river from the
    /// only nearby town took that town's name, and keeps none now unless MapKit names one), and a
    /// stay just off an island's shore, such as at a ferry quay, is on that island
    /// (`GeocodeResolver.offshoreIslandReachKm`), so its trip is titled by the island rather than
    /// by the island and the port. Every row is re-resolved once and changed stays retitle.
    nonisolated static let offlineGeocoderBackfillCompletedKey = "offlineGeocoderBackfillCompleted_v16"

    /// Re-geocode existing Stay, LocationPing, and HexVisit rows without a CloudKit schema change.
    /// Save bounded chunks and yield between them; latch completion once per device.
    nonisolated static func runOfflineGeocoderBackfillIfNeeded(
        modelContainer container: ModelContainer = AppDelegate.modelContainer,
        defaults: UserDefaults = .standard
    ) async {
        guard !defaults.bool(forKey: offlineGeocoderBackfillCompletedKey) else { return }

        let logger = Logger(subsystem: "com.travellog.app", category: "OfflineGeocoderBackfill")
        // This key's pass exists to apply the current country layer and metro naming; a bundle
        // built before them would latch the key with the old answers. (A database that fails to
        // open is the backfill's own unavailable case.)
        if let naming = await GeocodeResolver.shared.metroNaming(), !naming.meetsExpectedPolicies {
            logger.error("Bundled geocoder predates metro naming policy \(GeocodeResolver.expectedMetroNamingPolicy) or country layer \(GeocodeResolver.expectedCountryLayerPolicy); the backfill stays owed.")
            return
        }
        logger.info("Starting Stage 1 offline-geocoder backfill.")

        let passStartedAt = Date.now
        let result = await backfillOfflineGeocoder(modelContainer: container, defaults: defaults)
        // Widgets read trip countries and titles from the shared store; the extension does not
        // see in-process change bumps.
        if result.recomputedTrips > 0 || result.updatedHomes > 0 {
            await MainActor.run { WidgetCenter.shared.reloadAllTimelines() }
        }

        // Latch only after successful saves so stale place data remains retryable.
        guard result.saved else {
            logger.error("Offline-geocoder backfill had a failed fetch/save or was stopped by a wipe; gate NOT set, will retry next launch.")
            return
        }
        guard mayLatchOneShotBackfill(
            processedRows: backfillRowCount(Stay.self, in: container), passStartedAt: passStartedAt) else {
            logger.info("Offline-geocoder backfill ran, but the store may still be hydrating; gate NOT set.")
            return
        }
        defaults.set(true, forKey: offlineGeocoderBackfillCompletedKey)
        logger.info("""
            Offline-geocoder backfill complete: \
            \(result.updatedStays) stay(s), \
            \(result.updatedPings) ping(s), \
            \(result.updatedHexVisits) hex visit(s), \
            \(result.updatedHomes) home(s) changed, \
            \(result.recomputedTrips) trip summary(ies) refreshed.
            """)
    }

    /// A ping coordinate by its exact bits, the backfill's memo key.
    nonisolated struct GeocoderBackfillCoordinate: Hashable, Sendable {
        let latitude: UInt64
        let longitude: UInt64

        init(latitude: Double, longitude: Double) {
            self.latitude = latitude.bitPattern
            self.longitude = longitude.bitPattern
        }
    }

    /// Most exact-coordinate answers the ping phase keeps before starting over.
    nonisolated static let geocoderBackfillCoordinateMemoLimit = 5_000

    #if DEBUG
    /// DEBUG test probe runs between apply chunks with NO gate held; it awaits a competing
    /// unit to verify the non-reentrant gate is free for other work.
    static var geocoderBackfillInterChunkProbe: (@Sendable () async -> Void)?
    #endif

    /// Awaits the DEBUG inter-chunk probe (no-op in Release / when unset).
    nonisolated private static func fireGeocoderBackfillInterChunkProbe() async {
        #if DEBUG
        let probe = await MainActor.run { geocoderBackfillInterChunkProbe }
        if let probe { await probe() }
        #endif
    }

    /// Internal worker test seam for GeocoderBackfillChunkingTests.
    /// Read each table a page at a time; resolve polygon queries and rate-limited MapKit
    /// fallback OUTSIDE the gate; apply short chunks by re-fetching rows on fresh contexts so
    /// SLC saves wait at most one chunk. Callers MUST invoke this outside PipelineGate:
    /// nested acquisition would self-deadlock.
    /// An apply writes only the fields whose value changes and saves only a chunk that
    /// changed: a same-value write is still a SwiftData change, and every device runs this
    /// pass, so rewriting unchanged rows would export the whole store to CloudKit again.
    /// The counts are of changed rows.
    /// No persisted cursor is needed: deterministic coalescing is idempotent, and completion
    /// latches only after every phase fetches and saves successfully and reads each table without a
    /// gap between pages, allowing restart after a kill.
    nonisolated static func backfillOfflineGeocoder(
        modelContainer: ModelContainer,
        gate: PipelineGate = .shared,
        defaults: UserDefaults = .standard
    ) async -> (updatedStays: Int, updatedPings: Int, updatedHexVisits: Int, updatedHomes: Int,
                recomputedTrips: Int, saved: Bool) {
        let logger = Logger(subsystem: "com.travellog.app", category: "OfflineGeocoderBackfill")

        // A database that failed to open answers every point with nil, like the open ocean:
        // such a pass would change nothing yet latch. It stays owed instead.
        guard await GeocodeResolver.shared.isAvailable() else {
            logger.error("Offline geocoder unavailable; the backfill stays owed.")
            return (0, 0, 0, 0, 0, false)
        }

        // Latch only when every fetch and save succeeds; partial failures must retry.
        var allSaved = true
        typealias PingSnapshot = (identifier: PersistentIdentifier, id: UUID, lat: Double, lon: Double)
        typealias StaySnapshot = (identifier: PersistentIdentifier, id: UUID, lat: Double, lon: Double)
        typealias HexSnapshot = (identifier: PersistentIdentifier, id: UUID, cell: String, lat: Double, lon: Double)

        // Pings resolve at their own exact coordinate, memoized by its bits: a res-6 cell can
        // straddle a border or two towns, so one point's answer never stands in for another's.
        // The memo is bounded; a stationary run of pings still resolves once.
        var updatedPings = 0
        var resolvedByCoordinate: [GeocoderBackfillCoordinate: GeocodeResolver.Result?] = [:]
        var pingOffset = 0
        var previousPingLast: PersistentIdentifier?
        while true {
            // Phase 1 (UNGATED): snapshot one page of pings and resolve it.
            // Ping coordinates are immutable, so snapshot resolution needs no drift guard.
            // Every phase carries the physical row: UUID twins each get their own result.
            let pingDescriptor = FetchDescriptor<LocationPing>(
                sortBy: [SortDescriptor(\.timestamp), SortDescriptor(\.id)])
            guard let page = Self.geocoderBackfillPage(
                pingDescriptor, offset: pingOffset, pageSize: Self.geocoderBackfillPingPage,
                in: modelContainer, snapshot: { (ping: LocationPing) -> PingSnapshot? in
                    (identifier: ping.persistentModelID, id: ping.id,
                     lat: ping.latitude, lon: ping.longitude)
                }) else {
                allSaved = false
                break
            }
            if !Self.geocoderBackfillPageFollows(page, previousLast: previousPingLast) {
                logger.info("Pings were deleted between backfill pages; the pass stays unlatched.")
                allSaved = false
            }
            previousPingLast = page.last
            var pingResolutions: [(identifier: PersistentIdentifier, id: UUID, r: GeocodeResolver.Result)] = []
            for snapshot in page.rows {
                let key = GeocoderBackfillCoordinate(latitude: snapshot.lat, longitude: snapshot.lon)
                let r: GeocodeResolver.Result?
                if let cached = resolvedByCoordinate[key] {
                    r = cached
                } else {
                    r = await GeocodeResolver.shared.resolve(
                        latitude: snapshot.lat, longitude: snapshot.lon
                    )
                    if resolvedByCoordinate.count >= Self.geocoderBackfillCoordinateMemoLimit {
                        resolvedByCoordinate.removeAll(keepingCapacity: true)
                    }
                    resolvedByCoordinate[key] = .some(r)
                }
                if let r { pingResolutions.append((snapshot.identifier, snapshot.id, r)) }
            }

            // ---------- Phase 2 (GATED, chunked): apply ping resolutions ----------
            var pingIndex = 0
            while pingIndex < pingResolutions.count {
                let chunk = Array(pingResolutions[pingIndex ..< min(pingIndex + Self.geocoderBackfillPingChunk, pingResolutions.count)])
                pingIndex += chunk.count
                let outcome: (applied: Int, ok: Bool) = await gate.runReturning(touching: [.locationPing]) {
                    let context = ModelContext(modelContainer)
                    let ids = chunk.map(\.id)
                    let predicate = #Predicate<LocationPing> { ids.contains($0.id) }
                    guard let rows = try? context.fetch(FetchDescriptor<LocationPing>(predicate: predicate)),
                          let byIdentifier = try? Self.physicalBackfillRows(
                            for: chunk.map(\.identifier), fetchedByUUID: rows, fetchOne: { identifier in
                                try context.fetch(FetchDescriptor<LocationPing>(
                                    predicate: #Predicate<LocationPing> { $0.persistentModelID == identifier })).first
                            }) else {
                        return (0, false)
                    }
                    var applied = 0
                    for entry in chunk {
                        guard let ping = byIdentifier[entry.identifier] else { continue }
                        if ping.applyResolverResult(entry.r) { applied += 1 }
                    }
                    guard context.hasChanges else { return (0, true) }
                    do { try context.save() } catch {
                        logger.error("Per-chunk ping save failed: \(error.localizedDescription)")
                        return (applied, false)
                    }
                    return (applied, true)
                }
                updatedPings += outcome.applied
                if !outcome.ok { allSaved = false }
                await fireGeocoderBackfillInterChunkProbe()
            }
            guard let next = Self.nextGeocoderBackfillOffset(after: page, at: pingOffset) else { break }
            pingOffset = next
        }

        var updatedStays = 0
        var recomputedTrips = 0
        // Delete All Data advances this floor: a centroid snapshotted before it is never looked up after it.
        let wipeFloor = StayClusterer.wipeFloor(in: defaults)
        var stayOffset = 0
        var previousStayLast: PersistentIdentifier?
        stayPages: while true {
            // Phase 3 (UNGATED): snapshot one page of stays and resolve it with rate-limited
            // MapKit fallback. The cache caps requests at 30 per 60 seconds; dropped requests
            // retry through natural enrichment. Network awaits must never hold the gate.
            var stayDescriptor = FetchDescriptor<Stay>(
                sortBy: [SortDescriptor(\.startTime), SortDescriptor(\.id)])
            stayDescriptor.propertiesToFetch = [
                \.id, \.startTime, \.centroidLatitude, \.centroidLongitude,
                \.locality, \.administrativeArea, \.country, \.subLocality, \.metroName, \.islandName,
            ]
            guard let page = Self.geocoderBackfillPage(
                stayDescriptor, offset: stayOffset, pageSize: Self.geocoderBackfillStayPage,
                in: modelContainer, snapshot: { (stay: Stay) -> StaySnapshot? in
                    (identifier: stay.persistentModelID, id: stay.id,
                     lat: stay.centroidLatitude, lon: stay.centroidLongitude)
                }) else {
                allSaved = false
                break
            }
            if !Self.geocoderBackfillPageFollows(page, previousLast: previousStayLast) {
                logger.info("Stays were deleted between backfill pages; the pass stays unlatched.")
                allSaved = false
            }
            previousStayLast = page.last
            var stayResolutions: [(identifier: PersistentIdentifier, id: UUID, lat: Double, lon: Double,
                                   r: GeocodeResolver.Result)] = []
            for snapshot in page.rows {
                // Generation before floor, as in the locality fallback; a pass this check stops stays unlatched.
                let generation = await MapKitLocalityCache.shared.generation
                guard StayClusterer.wipeFloor(in: defaults) == wipeFloor else {
                    logger.info("Delete All Data committed during stay resolution; stopped.")
                    allSaved = false
                    break stayPages
                }
                if let r = await GeocodeResolver.shared.resolveWithFallback(
                    latitude: snapshot.lat, longitude: snapshot.lon, cacheGeneration: generation
                ) {
                    stayResolutions.append((snapshot.identifier, snapshot.id, snapshot.lat, snapshot.lon, r))
                }
            }

            // ---------- Phase 4 (GATED, chunked): apply stay resolutions ----------
            var stayIndex = 0
            while stayIndex < stayResolutions.count {
                let chunk = Array(stayResolutions[stayIndex ..< min(stayIndex + Self.geocoderBackfillStayChunk, stayResolutions.count)])
                stayIndex += chunk.count
                let outcome: (applied: Int, changedTrips: Int, ok: Bool) = await gate.runReturning(touching: [.stay, .trip]) {
                    let context = ModelContext(modelContainer)
                    let ids = chunk.map(\.id)
                    let predicate = #Predicate<Stay> { ids.contains($0.id) }
                    guard let rows = try? context.fetch(FetchDescriptor<Stay>(predicate: predicate)),
                          let byIdentifier = try? Self.physicalBackfillRows(
                            for: chunk.map(\.identifier), fetchedByUUID: rows, fetchOne: { identifier in
                                try context.fetch(FetchDescriptor<Stay>(
                                    predicate: #Predicate<Stay> { $0.persistentModelID == identifier })).first
                            }) else {
                        return (0, 0, false)
                    }
                    var applied = 0
                    var titleSnapshots: [ObjectIdentifier: TripTitleStore.ParentSemanticSnapshot] = [:]
                    for entry in chunk {
                        guard let stay = byIdentifier[entry.identifier] else { continue }
                        // A live ping can move the centroid during ungated resolution; re-resolve drifted stays
                        // at the CURRENT centroid offline. Skip on a miss rather than apply stale coordinates;
                        // MapKit fallback remains available through natural enrichment.
                        var result = entry.r
                        if abs(stay.centroidLatitude - entry.lat) > 0.0005
                            || abs(stay.centroidLongitude - entry.lon) > 0.0005 {
                            guard let fresh = await GeocodeResolver.shared.resolve(
                                latitude: stay.centroidLatitude, longitude: stay.centroidLongitude
                            ) else { continue }
                            result = fresh
                        }
                        // An unchanged stay is left clean: no write, no title snapshot.
                        let stored = StayPlaceFields(stay)
                        let fields = stored.resolved(by: result)
                        guard fields != stored else { continue }
                        if let trip = stay.trip {
                            let identity = ObjectIdentifier(trip)
                            if titleSnapshots[identity] == nil {
                                titleSnapshots[identity] =
                                    TripTitleStore.ParentSemanticSnapshot(
                                        trip: trip,
                                        semantic: TripTitleStore.semanticSnapshot(
                                            for: trip))
                            }
                        }
                        fields.apply(to: stay)
                        applied += 1
                    }
                    guard applied > 0 else { return (0, 0, true) }
                    let changedTrips: Int
                    do {
                        changedTrips = try TripTitleStore.invalidateChangedParentTitles(
                            from: Array(titleSnapshots.values), in: context)
                        if changedTrips > 0 { Self.oweLocalizedTitleRefill() }
                        try context.save()
                    } catch {
                        context.rollback()
                        logger.error("Per-chunk stay save failed: \(error.localizedDescription)")
                        return (0, 0, false)
                    }
                    return (applied, changedTrips, true)
                }
                updatedStays += outcome.applied
                recomputedTrips += outcome.changedTrips
                if !outcome.ok { allSaved = false }
                await fireGeocoderBackfillInterChunkProbe()
            }
            guard let next = Self.nextGeocoderBackfillOffset(after: page, at: stayOffset) else { break }
            stayOffset = next
        }

        var updatedHexVisits = 0
        var hexOffset = 0
        var previousHexLast: PersistentIdentifier?
        while true {
            // Phase 5 (UNGATED): snapshot one page of hex visits and resolve their immutable
            // CENTERS; no drift guard is needed. Do not reuse the ping-coordinate memo: different
            // points within one cell can resolve differently. Same-UUID HexVisits can be
            // different cells, so each row keeps its own cell witness.
            let hexDescriptor = FetchDescriptor<HexVisit>(
                sortBy: [SortDescriptor(\.firstVisited), SortDescriptor(\.id)])
            guard let page = Self.geocoderBackfillPage(
                hexDescriptor, offset: hexOffset, pageSize: Self.geocoderBackfillHexPage,
                in: modelContainer, snapshot: { (hex: HexVisit) -> HexSnapshot? in
                    (identifier: hex.persistentModelID, id: hex.id, cell: hex.h3Index,
                     lat: hex.centerLatitude, lon: hex.centerLongitude)
                }) else {
                allSaved = false
                break
            }
            if !Self.geocoderBackfillPageFollows(page, previousLast: previousHexLast) {
                logger.info("Hex visits were deleted between backfill pages; the pass stays unlatched.")
                allSaved = false
            }
            previousHexLast = page.last
            var hexResolutions: [(identifier: PersistentIdentifier, id: UUID, cell: String,
                                  r: GeocodeResolver.Result)] = []
            for snapshot in page.rows {
                if let r = await GeocodeResolver.shared.resolve(
                    latitude: snapshot.lat, longitude: snapshot.lon
                ) {
                    hexResolutions.append((snapshot.identifier, snapshot.id, snapshot.cell, r))
                }
            }

            // ---------- Phase 6 (GATED, chunked): apply hex resolutions ----------
            var hexIndex = 0
            while hexIndex < hexResolutions.count {
                let chunk = Array(hexResolutions[hexIndex ..< min(hexIndex + Self.geocoderBackfillHexChunk, hexResolutions.count)])
                hexIndex += chunk.count
                let outcome: (applied: Int, ok: Bool) = await gate.runReturning(touching: [.hexVisit]) {
                    let context = ModelContext(modelContainer)
                    let ids = chunk.map(\.id)
                    let predicate = #Predicate<HexVisit> { ids.contains($0.id) }
                    // A HexVisit ID repair can re-key a row after the snapshot; the
                    // identifier lookup still finds it.
                    guard let rows = try? context.fetch(FetchDescriptor<HexVisit>(predicate: predicate)),
                          let byIdentifier = try? Self.physicalBackfillRows(
                            for: chunk.map(\.identifier), fetchedByUUID: rows, fetchOne: { identifier in
                                try context.fetch(FetchDescriptor<HexVisit>(
                                    predicate: #Predicate<HexVisit> { $0.persistentModelID == identifier })).first
                            }) else {
                        return (0, false)
                    }
                    var applied = 0
                    for entry in chunk {
                        guard let hex = byIdentifier[entry.identifier], hex.h3Index == entry.cell else { continue }
                        let r = entry.r
                        var changed = false
                        // Country-name guard — shared definition: `Result.localityForStorage`.
                        // Outer non-nil test preserves clear-vs-keep semantics; a cell that moved
                        // country drops the old country's town.
                        if r.bestLocalityName != nil {
                            changed = hex.setIfChanged(\.locality, r.localityForStorage) || changed
                        } else if r.isStaleLocality(hex.locality) || r.movesCountry(from: hex.isoCountryCode) {
                            changed = hex.setIfChanged(\.locality, nil) || changed  // `_v9`, see `StayPlaceFields`
                        }
                        // Coalesce instead of wipe — see Stay block above for
                        // the rationale.
                        changed = hex.setIfChanged(\.country, r.country ?? hex.country) || changed
                        changed = hex.setIfChanged(\.isoCountryCode, r.isoCountryCode ?? hex.isoCountryCode) || changed
                        if changed { applied += 1 }
                    }
                    guard context.hasChanges else { return (0, true) }
                    do { try context.save() } catch {
                        logger.error("Per-chunk hex save failed: \(error.localizedDescription)")
                        return (applied, false)
                    }
                    return (applied, true)
                }
                updatedHexVisits += outcome.applied
                if !outcome.ok { allSaved = false }
                await fireGeocoderBackfillInterChunkProbe()
            }
            guard let next = Self.nextGeocoderBackfillOffset(after: page, at: hexOffset) else { break }
            hexOffset = next
        }

        // Phases 7 and 8: homes and temporary homes. A title keeps a home's town out of a trip
        // only in the home's country (`TripTitleStore.isHomePlace`), so a home filed across the
        // border would make its own town a destination once its stays move back.
        let homes = await backfillHomeCountries(modelContainer: modelContainer, gate: gate)
        if !homes.ok { allSaved = false }

        return (
            updatedStays: updatedStays,
            updatedPings: updatedPings,
            updatedHexVisits: updatedHexVisits,
            updatedHomes: homes.updated,
            recomputedTrips: recomputedTrips,
            saved: allSaved
        )
    }

    /// Re-resolves the country of every Home and TemporaryHome. Only a row the resolver puts in
    /// another country changes: its country, code and province are replaced; its locality, which
    /// can be a name the user typed, stays. A changed row owes the trip summary pass, which
    /// derives every summary and generated title again with the new home places. Callers MUST
    /// invoke this outside PipelineGate.
    nonisolated static func backfillHomeCountries(
        modelContainer: ModelContainer, gate: PipelineGate = .shared
    ) async -> (updated: Int, ok: Bool) {
        let logger = Logger(subsystem: "com.travellog.app", category: "OfflineGeocoderBackfill")
        typealias HomeSnapshot = (identifier: PersistentIdentifier, lat: Double, lon: Double)
        // Phase 7 (UNGATED): snapshot both tables; there are a handful of rows.
        let snapshots: (homes: [HomeSnapshot], temporary: [HomeSnapshot])? = autoreleasepool {
            let context = ModelContext(modelContainer)
            context.autosaveEnabled = false
            guard let homes = try? context.fetch(FetchDescriptor<Home>()),
                  let temporary = try? context.fetch(FetchDescriptor<TemporaryHome>()) else { return nil }
            return (homes.map { ($0.persistentModelID, $0.latitude, $0.longitude) },
                    temporary.map { ($0.persistentModelID, $0.latitude, $0.longitude) })
        }
        guard let snapshots else {
            logger.error("Homes unreadable; their countries were not checked.")
            return (0, false)
        }
        var homeResults: [(snapshot: HomeSnapshot, r: GeocodeResolver.Result)] = []
        for snapshot in snapshots.homes {
            if let r = await GeocodeResolver.shared.resolve(latitude: snapshot.lat, longitude: snapshot.lon) {
                homeResults.append((snapshot, r))
            }
        }
        var temporaryResults: [(snapshot: HomeSnapshot, r: GeocodeResolver.Result)] = []
        for snapshot in snapshots.temporary {
            if let r = await GeocodeResolver.shared.resolve(latitude: snapshot.lat, longitude: snapshot.lon) {
                temporaryResults.append((snapshot, r))
            }
        }
        guard !homeResults.isEmpty || !temporaryResults.isEmpty else { return (0, true) }

        // Phase 8 (GATED): apply to rows still at the snapshotted point.
        let homeEntries = homeResults
        let temporaryEntries = temporaryResults
        return await gate.runReturning(touching: [.home, .temporaryHome]) {
            let context = ModelContext(modelContainer)
            var updated = 0
            do {
                for entry in homeEntries {
                    let identifier = entry.snapshot.identifier
                    guard let home = try context.fetch(FetchDescriptor<Home>(
                        predicate: #Predicate<Home> { $0.persistentModelID == identifier })).first,
                          !home.isDeleted,
                          home.latitude == entry.snapshot.lat, home.longitude == entry.snapshot.lon,
                          entry.r.movesCountry(from: home.isoCountryCode) else { continue }
                    home.setIfChanged(\.isoCountryCode, entry.r.isoCountryCode)
                    home.setIfChanged(\.country, entry.r.country ?? home.country)
                    home.setIfChanged(\.administrativeArea, entry.r.administrativeArea)
                    updated += 1
                }
                for entry in temporaryEntries {
                    let identifier = entry.snapshot.identifier
                    guard let home = try context.fetch(FetchDescriptor<TemporaryHome>(
                        predicate: #Predicate<TemporaryHome> { $0.persistentModelID == identifier })).first,
                          !home.isDeleted,
                          home.latitude == entry.snapshot.lat, home.longitude == entry.snapshot.lon,
                          entry.r.movesCountry(from: home.isoCountryCode) else { continue }
                    home.setIfChanged(\.isoCountryCode, entry.r.isoCountryCode)
                    home.setIfChanged(\.country, entry.r.country ?? home.country)
                    home.setIfChanged(\.administrativeArea, entry.r.administrativeArea)
                    updated += 1
                }
                guard updated > 0 else { return (0, true) }
                // Recorded before the save, so a kill between the two still owes the pass.
                TripTitleStore.oweSummaryRefresh()
                try context.save()
                return (updated, true)
            } catch {
                context.rollback()
                logger.error("Home country save failed: \(error.localizedDescription)")
                return (0, false)
            }
        }
    }

    /// Each apply chunk owns one short gate unit so wake-ping saves wait at most one chunk.
    /// Stay chunks are smaller because centroid drift can require re-resolution.
    nonisolated static let geocoderBackfillPingChunk = 500
    nonisolated static let geocoderBackfillStayChunk = 100
    nonisolated static let geocoderBackfillHexChunk = 200

    /// Rows one snapshot page reads, so no pass holds a whole table.
    nonisolated static let geocoderBackfillPingPage = 2_000
    nonisolated static let geocoderBackfillStayPage = 500
    nonisolated static let geocoderBackfillHexPage = 1_000

    /// Rows each page rereads from the end of the one before it. A row deleted
    /// ahead of the window between two pages shifts it; the overlap keeps such
    /// shifts from skipping a row (a reread row resolves to no change). A shift
    /// past the overlap is caught by `geocoderBackfillPageFollows`.
    nonisolated static let geocoderBackfillPageOverlap = 32

    /// One page of a table, read by its own short-lived context; `snapshot`
    /// copies the scalars of each row the pass resolves (nil skips the row) and
    /// keeps no model. `last` is the physical row the page ended on. Nil on a
    /// failed read.
    nonisolated private static func geocoderBackfillPage<T: PersistentModel, Snapshot>(
        _ descriptor: FetchDescriptor<T>, offset: Int, pageSize: Int,
        in container: ModelContainer, snapshot: (T) -> Snapshot?
    ) -> GeocoderBackfillPage<Snapshot>? {
        var descriptor = descriptor
        descriptor.fetchOffset = offset
        descriptor.fetchLimit = pageSize
        return autoreleasepool {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            guard let rows = try? context.fetch(descriptor) else { return nil }
            return GeocoderBackfillPage(
                rows: rows.compactMap(snapshot), fetched: rows.count, pageSize: pageSize,
                identifiers: Set(rows.map(\.persistentModelID)), last: rows.last?.persistentModelID)
        }
    }

    nonisolated struct GeocoderBackfillPage<Snapshot> {
        let rows: [Snapshot]
        let fetched: Int
        let pageSize: Int
        let identifiers: Set<PersistentIdentifier>
        let last: PersistentIdentifier?
    }

    /// The next page's offset, or nil after the last page.
    nonisolated private static func nextGeocoderBackfillOffset<Snapshot>(
        after page: GeocoderBackfillPage<Snapshot>, at offset: Int
    ) -> Int? {
        guard page.fetched == page.pageSize else { return nil }
        return offset + max(page.fetched - geocoderBackfillPageOverlap, 1)
    }

    /// Whether `page` still holds the row the page before it ended on. Rows
    /// deleted ahead of the window between two pages shift it; past the overlap
    /// the row the previous page ended on falls before the new window and the
    /// rows between them are never read. A pass that cannot show continuity
    /// does not latch, so the next launch reads the table again (a row whose
    /// sort key moved reads the same way: a missed latch, never a skipped row
    /// counted as done).
    nonisolated static func geocoderBackfillPageFollows<Snapshot>(
        _ page: GeocoderBackfillPage<Snapshot>, previousLast: PersistentIdentifier?
    ) -> Bool {
        guard let previousLast else { return true }
        return page.identifiers.contains(previousLast)
    }

    /// Apply-chunk rows keyed by physical identity, so each UUID twin takes its
    /// own snapshot's result. The one UUID fetch covers the chunk; an entry it
    /// missed (re-keyed or deleted since the snapshot) is looked up by identifier.
    /// A deleted row is skipped; a failed read throws.
    nonisolated private static func physicalBackfillRows<T: PersistentModel>(
        for identifiers: [PersistentIdentifier], fetchedByUUID: [T],
        fetchOne: (PersistentIdentifier) throws -> T?
    ) throws -> [PersistentIdentifier: T] {
        var rows: [PersistentIdentifier: T] = [:]
        for row in fetchedByUUID where !row.isDeleted { rows[row.persistentModelID] = row }
        for identifier in identifiers where rows[identifier] == nil {
            if let row = try fetchOne(identifier), !row.isDeleted { rows[identifier] = row }
        }
        return rows
    }

    // MARK: - Stale stay geocodes (completed CloudKit imports)

    /// Re-resolves each stay `scope` names that a device on an older build geocoded differently
    /// from the bundled database and that arrived after this device's backfill latched: one that
    /// still carries a metro name the database replaced (`GeocodeResolver.MetroNaming`, matched
    /// by name and country code), or whose stored country is not the one the country layer or
    /// admin-1 polygon gives its centroid (`GeocodeResolver.countryCode`, a few polygon lookups
    /// per stay; a stay near a border an older build filed across it). Each candidate is
    /// resolved again and takes the backfill's fields (`StayPlaceFields`), so no string is ever
    /// replaced blindly; a stay that changes country drops the old country's province, metro,
    /// locality and neighbourhood. A changed stay's trip has its summary and generated titles
    /// derived again in the same save (a custom name never changes). Callers MUST invoke this
    /// outside PipelineGate. True when every read and save succeeded.
    nonisolated static func repairStaleStayGeocodes(
        modelContainer: ModelContainer,
        scope: StoredTitleCheckScope = .all,
        gate: PipelineGate = .shared
    ) async -> Bool {
        let logger = Logger(subsystem: "com.travellog.app", category: "StaleStayGeocodeRepair")
        guard let naming = await GeocodeResolver.shared.metroNaming() else {
            logger.error("Offline geocoder unavailable; stale stay geocodes not checked.")
            return false
        }
        // A bundle older than the app's policies would write its own stale answers.
        guard naming.meetsExpectedPolicies else {
            logger.error("Bundled geocoder predates the app's policies; stale stay geocodes not checked.")
            return false
        }

        // Phase 1 (UNGATED): the physical rows in scope, by identifier.
        typealias Snapshot = (identifier: PersistentIdentifier, lat: Double, lon: Double,
                              metroName: String?, isoCountryCode: String?)
        let context = ModelContext(modelContainer)
        func snapshot(_ stay: Stay) -> Snapshot? {
            guard !stay.isDeleted else { return nil }
            return (stay.persistentModelID, stay.centroidLatitude, stay.centroidLongitude,
                    stay.metroName, stay.isoCountryCode)
        }
        var snapshots: [Snapshot] = []
        do {
            switch scope {
            case .all:
                var descriptor = FetchDescriptor<Stay>()
                descriptor.propertiesToFetch = [
                    \.id, \.metroName, \.isoCountryCode, \.centroidLatitude, \.centroidLongitude,
                ]
                snapshots = try context.fetch(descriptor).compactMap(snapshot)
            case .changed(_, let stayRows):
                for row in stayRows {
                    if let stay = try context.fetch(FetchDescriptor<Stay>(
                        predicate: #Predicate<Stay> { $0.persistentModelID == row })).first,
                       let found = snapshot(stay) {
                        snapshots.append(found)
                    }
                }
            }
        } catch {
            logger.error("Stays unreadable; stale stay geocodes not checked.")
            return false
        }

        // Phase 2 (UNGATED): pick the stale rows and resolve them offline. A point the resolver
        // gives nothing for keeps what it has.
        var resolved: [(snapshot: Snapshot, r: GeocodeResolver.Result)] = []
        for entry in snapshots {
            var stale = naming.supersedes(metroName: entry.metroName, isoCountryCode: entry.isoCountryCode)
            if !stale, let stored = entry.isoCountryCode,
               let current = await GeocodeResolver.shared.countryCode(latitude: entry.lat, longitude: entry.lon) {
                stale = current != stored
            }
            guard stale, let r = await GeocodeResolver.shared.resolve(
                latitude: entry.lat, longitude: entry.lon) else { continue }
            resolved.append((entry, r))
        }
        guard !resolved.isEmpty else { return true }

        // Phase 3 (GATED, chunked): apply to rows still at the snapshotted point.
        var allSaved = true
        var repaired = 0
        var index = 0
        while index < resolved.count {
            let chunk = Array(resolved[index ..< min(index + Self.geocoderBackfillStayChunk, resolved.count)])
            index += chunk.count
            let outcome: (applied: Int, ok: Bool) = await gate.runReturning(touching: [.stay, .trip]) {
                let context = ModelContext(modelContainer)
                var applied = 0
                var titleSnapshots: [ObjectIdentifier: TripTitleStore.ParentSemanticSnapshot] = [:]
                do {
                    for entry in chunk {
                        let identifier = entry.snapshot.identifier
                        guard let stay = try context.fetch(FetchDescriptor<Stay>(
                            predicate: #Predicate<Stay> { $0.persistentModelID == identifier })).first,
                              !stay.isDeleted,
                              stay.centroidLatitude == entry.snapshot.lat,
                              stay.centroidLongitude == entry.snapshot.lon else { continue }
                        let stored = StayPlaceFields(stay)
                        let fields = stored.resolved(by: entry.r)
                        guard fields != stored else { continue }
                        if let trip = stay.trip, titleSnapshots[ObjectIdentifier(trip)] == nil {
                            titleSnapshots[ObjectIdentifier(trip)] = TripTitleStore.ParentSemanticSnapshot(
                                trip: trip, semantic: TripTitleStore.semanticSnapshot(for: trip))
                        }
                        fields.apply(to: stay)
                        applied += 1
                    }
                    guard applied > 0 else { return (0, true) }
                    let changedTrips = try TripTitleStore.invalidateChangedParentTitles(
                        from: Array(titleSnapshots.values), in: context)
                    if changedTrips > 0 { Self.oweLocalizedTitleRefill() }
                    try context.save()
                    return (applied, true)
                } catch {
                    context.rollback()
                    logger.error("Stale stay geocode repair save failed: \(error.localizedDescription)")
                    return (0, false)
                }
            }
            repaired += outcome.applied
            if !outcome.ok { allSaved = false }
        }
        if repaired > 0 {
            logger.info("Re-resolved \(repaired) stay(s) an older build had geocoded differently.")
        }
        return allSaved
    }
}

/// The place fields an offline re-resolving pass (the geocoder backfill, the stale-geocode
/// repair) stores for a stay, and the one rule for deriving them from a resolver answer.
nonisolated struct StayPlaceFields: Equatable {
    var locality: String?
    var administrativeArea: String?
    var country: String?
    var isoCountryCode: String?
    var subLocality: String?
    var metroName: String?
    var islandName: String?

    init(_ stay: Stay) {
        locality = stay.locality
        administrativeArea = stay.administrativeArea
        country = stay.country
        isoCountryCode = stay.isoCountryCode
        subLocality = stay.subLocality
        metroName = stay.metroName
        islandName = stay.islandName
    }

    /// These fields after `result`. A missing answer keeps the stored value (an island-only
    /// hit can omit the country; centroid drift can miss a polygon), except where the result
    /// says it is gone: a demoted landmass clears its island and the locality named after it,
    /// a town across the border clears the locality named after it (`Result.isStaleLocality`),
    /// a confirmed absent metro clears the metro, and a stay the result puts in another
    /// country drops the old country's province, metro, locality and neighbourhood.
    func resolved(by result: GeocodeResolver.Result) -> StayPlaceFields {
        var fields = self
        let movesCountry = result.movesCountry(from: isoCountryCode)
        // Country-name guard — shared definition: `Result.localityForStorage`. Outer non-nil
        // test preserves clear-vs-keep semantics (guard fired → clear; no candidate → keep).
        if result.bestLocalityName != nil {
            fields.locality = result.localityForStorage
        } else if result.isStaleLocality(locality) || movesCountry {
            fields.locality = nil
        }
        fields.administrativeArea = movesCountry
            ? result.administrativeArea : result.administrativeArea ?? administrativeArea
        fields.country = result.country ?? country
        fields.isoCountryCode = result.isoCountryCode ?? isoCountryCode
        fields.subLocality = movesCountry ? result.subLocalityName : result.subLocalityName ?? subLocality
        fields.metroName = result.metroForStorage(replacing: metroName, storedIsoCountryCode: isoCountryCode)
        if let island = result.islandName {
            fields.islandName = island
        } else if result.demotedIslandName != nil {
            // A confirmed demoted landmass must not survive the island-name coalesce.
            fields.islandName = nil
        }
        return fields
    }

    /// Writes the fields whose value changes (`setIfChanged`).
    func apply(to stay: Stay) {
        stay.setIfChanged(\.locality, locality)
        stay.setIfChanged(\.administrativeArea, administrativeArea)
        stay.setIfChanged(\.country, country)
        stay.setIfChanged(\.isoCountryCode, isoCountryCode)
        stay.setIfChanged(\.subLocality, subLocality)
        stay.setIfChanged(\.metroName, metroName)
        stay.setIfChanged(\.islandName, islandName)
    }
}
