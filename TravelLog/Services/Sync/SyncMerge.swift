//
//  SyncMerge.swift
//  TravelLog
//
//  What a record becomes when the local copy and the server copy meet: on a
//  serverRecordChanged conflict, and when a fetched record lands on a row
//  with unsent local changes. Pure functions over column values.
//
//  Columns not locally dirty are, by construction, the values of the last
//  server version this device saw, so `server[c] != local[c]` on such a
//  column means the server changed it. Dirty columns cannot be compared
//  with a base, so the local value stands unless an entity rule decides.
//

import Foundation

nonisolated enum SyncMerge {

    /// The merged columns for `entity`. `localDirty` = columns changed
    /// locally since the last server version (change_log masks, unioned).
    static func merge(
        entity: String, local: SyncColumns, server: SyncColumns, localDirty: Set<String>
    ) -> SyncColumns {
        guard let descriptor = SyncRecordNaming.descriptor(for: entity) else {
            return perField(local: local, server: server, localDirty: localDirty, groups: .none)
        }
        switch descriptor.merge {
        case .perField(let groups):
            return perField(local: local, server: server, localDirty: localDirty, groups: groups)
        case .hexVisit:
            return hexVisit(local: local, server: server, localDirty: localDirty)
        case .yearWrapped:
            return yearWrapped(local: local, server: server, localDirty: localDirty)
        case .plannedTrip:
            return plannedTrip(local: local, server: server, localDirty: localDirty)
        case .home:
            return home(local: local, server: server, localDirty: localDirty)
        case .temporaryHome:
            return temporaryHome(local: local, server: server)
        case .photoImportState:
            return photoImportState(local: local, server: server)
        }
    }

    // MARK: - Generic per-field

    static func perField(
        local: SyncColumns, server: SyncColumns, localDirty: Set<String>, groups: SyncColumnGroups
    ) -> SyncColumns {
        var result = server
        var handled: Set<String> = []
        for group in groups.groups {
            let columns = group.columns.filter { local[$0] != nil || server[$0] != nil }
            handled.formUnion(columns)
            let dirty = Set(columns).intersection(localDirty)
            guard !dirty.isEmpty else { continue }
            let anchors = group.anchors.isEmpty ? columns : group.anchors
            if !dirty.isDisjoint(with: anchors) {
                // This device rewrote the anchor: its whole copy stands.
                for c in columns { result[c] = local[c] ?? server[c] }
            } else if anchors.contains(where: { server[$0] != local[$0] }) {
                // The server moved the anchor this device only derived from:
                // the server's whole copy stands, derived values included.
                continue
            } else {
                for c in dirty { result[c] = local[c] ?? server[c] }
            }
        }
        for c in localDirty.subtracting(handled) {
            if let value = local[c] { result[c] = value }
        }
        return result
    }

    // MARK: - HexVisit

    /// Earliest first visit, latest last visit, the larger count (idempotent,
    /// so a re-merge never inflates it), locality filled only when absent and
    /// the country name and ISO code moving as a pair. All but the fills are
    /// order-independent.
    static func hexVisit(local: SyncColumns, server: SyncColumns, localDirty: Set<String>) -> SyncColumns {
        var result = perField(local: local, server: server, localDirty: localDirty, groups: .none)
        result["first_visited"] = minValue(local["first_visited"], server["first_visited"])
        result["last_visited"] = maxValue(local["last_visited"], server["last_visited"])
        result["visit_count"] = maxValue(local["visit_count"], server["visit_count"])

        let (preferred, other) = localDirty.contains("locality") ? (local, server) : (server, local)
        result["locality"] = nonNull(preferred["locality"]) ?? other["locality"] ?? .null

        let pairDirty = localDirty.contains("country") || localDirty.contains("iso_country_code")
        let (mine, theirs) = pairDirty ? (local, server) : (server, local)
        var country = mine["country"] ?? .null
        var iso = mine["iso_country_code"] ?? .null
        let otherCountry = theirs["country"] ?? .null
        let otherISO = theirs["iso_country_code"] ?? .null
        // One donor's pair, or a half filled from a copy that agrees on the
        // other half; never a country from one copy and a code from another
        // that says nothing about it.
        if country == .null, iso == .null {
            (country, iso) = (otherCountry, otherISO)
        } else if iso == .null, otherCountry == country {
            iso = otherISO
        } else if country == .null, otherISO == iso {
            country = otherCountry
        }
        result["country"] = country
        result["iso_country_code"] = iso
        return result
    }

    // MARK: - YearWrapped

    /// A recap's generation content set, which moves as a whole.
    static let yearWrappedContent = [
        "year_narrative", "year_narrative_source_raw", "stats_data",
        "weather_coverage", "transit_coverage", "generated_at",
    ]

    /// The newest generation's content set as a whole, and the earliest
    /// `viewed_at`, so a regenerated recap is not "New" again for a year the
    /// user already opened on any device.
    static func yearWrapped(local: SyncColumns, server: SyncColumns, localDirty: Set<String>) -> SyncColumns {
        var result = perField(local: local, server: server, localDirty: localDirty, groups: .none)
        let localGen = real(local["generated_at"]) ?? -.infinity
        let serverGen = real(server["generated_at"]) ?? -.infinity
        let donor = localGen > serverGen ? local : server
        for c in yearWrappedContent { result[c] = donor[c] ?? .null }
        result["viewed_at"] = minNonNull(local["viewed_at"], server["viewed_at"])
        return result
    }

    // MARK: - PlannedTrip

    static func plannedTripStatusPriority(_ raw: String?) -> Int {
        switch raw {
        case "matched": 3
        case "dismissed": 2
        case "expired": 1
        default: 0
        }
    }

    static func plannedTripConfidencePriority(_ raw: String?) -> Int {
        switch raw {
        case "high": 2
        case "medium": 1
        default: 0
        }
    }

    static let plannedTripResolution = SyncColumnGroups.Group(
        columns: ["resolved_latitude", "resolved_longitude", "resolved_locality",
                  "resolved_country", "resolved_iso_country_code",
                  "distance_from_home_km", "forecast_weather_data"],
        anchors: ["resolved_latitude", "resolved_longitude"])

    /// The more advanced lifecycle state with its matched trip, the higher
    /// confidence, the union of signal tags, the latest sighting; the
    /// resolution moves as one unit and fills a copy that has none.
    static func plannedTrip(local: SyncColumns, server: SyncColumns, localDirty: Set<String>) -> SyncColumns {
        var result = perField(
            local: local, server: server, localDirty: localDirty,
            groups: SyncColumnGroups(groups: [
                plannedTripResolution,
                .init(columns: ["status_raw", "matched_trip_id"]),
            ]))

        let localStatus = plannedTripStatusPriority(text(local["status_raw"]))
        let serverStatus = plannedTripStatusPriority(text(server["status_raw"]))
        if localStatus != serverStatus {
            let lead = localStatus > serverStatus ? local : server
            result["status_raw"] = lead["status_raw"] ?? .null
            result["matched_trip_id"] = lead["matched_trip_id"] ?? .null
        }

        if result["resolved_latitude"] == .null || result["resolved_longitude"] == .null {
            for donor in [server, local]
            where nonNull(donor["resolved_latitude"]) != nil && nonNull(donor["resolved_longitude"]) != nil {
                for c in plannedTripResolution.columns { result[c] = donor[c] ?? .null }
                break
            }
        }

        if plannedTripConfidencePriority(text(local["confidence_raw"]))
            > plannedTripConfidencePriority(text(result["confidence_raw"])) {
            result["confidence_raw"] = local["confidence_raw"]
        }
        if plannedTripConfidencePriority(text(server["confidence_raw"]))
            > plannedTripConfidencePriority(text(result["confidence_raw"])) {
            result["confidence_raw"] = server["confidence_raw"]
        }

        let signals = Set(tags(local["signals_raw"]) + tags(server["signals_raw"])).sorted()
        result["signals_raw"] = .text(signals.joined(separator: ","))
        result["last_seen_at"] = maxValue(local["last_seen_at"], server["last_seen_at"])
        result["created_at"] = minValue(local["created_at"], server["created_at"])
        return result
    }

    // MARK: - Home

    /// The earliest coverage start and the wider radius, so a merge never
    /// shrinks home history or coverage; labels fill only when absent.
    static func home(local: SyncColumns, server: SyncColumns, localDirty: Set<String>) -> SyncColumns {
        var result = perField(
            local: local, server: server, localDirty: localDirty,
            groups: SyncColumnGroups(groups: [
                .init(columns: ["country", "iso_country_code"]),
            ]))
        result["started_at"] = minValue(local["started_at"], server["started_at"])
        result["radius_km"] = maxValue(local["radius_km"], server["radius_km"])
        if text(result["label"])?.isEmpty ?? true {
            for donor in [server, local] where !(text(donor["label"])?.isEmpty ?? true) {
                result["label"] = donor["label"]; break
            }
        }
        for c in ["locality", "administrative_area"] where result[c] == nil || result[c] == .null {
            result[c] = nonNull(server[c]) ?? local[c] ?? .null
        }
        if result["country"] == nil || result["country"] == .null {
            let donor = nonNull(server["country"]) != nil ? server : local
            result["country"] = donor["country"] ?? .null
            result["iso_country_code"] = donor["iso_country_code"] ?? .null
        }
        return result
    }

    // MARK: - TemporaryHome

    /// One whole copy, ranked as `HomeAnchors` ranks same-id rows: the
    /// latest `modified_at`, then the higher `coverage_revision`, then the
    /// earliest `created_at`, then the smaller stored content. `removed_at`
    /// only grows: no copy un-removes a temporary home.
    static func temporaryHome(local: SyncColumns, server: SyncColumns) -> SyncColumns {
        let winner = temporaryHomeOutranks(local, server) ? local : server
        let loser = temporaryHomeOutranks(local, server) ? server : local
        var result = winner
        if nonNull(result["removed_at"]) == nil, let removed = nonNull(loser["removed_at"]) {
            result["removed_at"] = removed
        }
        return result
    }

    static func temporaryHomeOutranks(_ a: SyncColumns, _ b: SyncColumns) -> Bool {
        let (ma, mb) = (real(a["modified_at"]) ?? 0, real(b["modified_at"]) ?? 0)
        if ma != mb { return ma > mb }
        let (ra, rb) = (int(a["coverage_revision"]) ?? 0, int(b["coverage_revision"]) ?? 0)
        if ra != rb { return ra > rb }
        let (ca, cb) = (real(a["created_at"]) ?? 0, real(b["created_at"]) ?? 0)
        if ca != cb { return ca < cb }
        let (sa, sb) = (temporaryHomeContent(a), temporaryHomeContent(b))
        if sa != sb { return sa.lexicographicallyPrecedes(sb) }
        return false
    }

    /// Every stored field the ranks above do not cover, in a fixed order,
    /// nil and empty distinct.
    private static func temporaryHomeContent(_ row: SyncColumns) -> [String] {
        ["label", "latitude", "longitude", "radius_km", "locality", "administrative_area",
         "country", "iso_country_code", "started_at", "ended_at", "time_zone_identifier",
         "removed_at", "kept_trip_ids"].map { sortKey(row[$0]) }
    }

    // MARK: - PhotoImportState

    /// The singleton import session as one whole copy: the newer writer
    /// generation (`started_at`, bumped by every start, resume and takeover),
    /// then the newer checkpoint. Mixing fields of two sessions would pair
    /// one device's watermark with another's generation. A cancel request
    /// for the winning generation survives either way.
    static func photoImportState(local: SyncColumns, server: SyncColumns) -> SyncColumns {
        let (ls, ss) = (real(local["started_at"]) ?? 0, real(server["started_at"]) ?? 0)
        let (lu, su) = (real(local["last_updated"]) ?? 0, real(server["last_updated"]) ?? 0)
        let localWins = ls != ss ? ls > ss : lu > su
        var result = localWins ? local : server
        if ls == ss, int(local["cancel_requested"]) == 1 || int(server["cancel_requested"]) == 1 {
            result["cancel_requested"] = .integer(1)
        }
        result["id"] = server["id"] ?? local["id"]
        return result
    }

    // MARK: - Value helpers

    static func real(_ v: SyncValue?) -> Double? {
        switch v {
        case .real(let x): x
        case .integer(let x): Double(x)
        default: nil
        }
    }

    static func int(_ v: SyncValue?) -> Int64? {
        switch v {
        case .integer(let x): x
        case .real(let x): Int64(exactly: x)
        default: nil
        }
    }

    static func text(_ v: SyncValue?) -> String? {
        if case .text(let s) = v { return s }
        return nil
    }

    static func nonNull(_ v: SyncValue?) -> SyncValue? {
        guard let v, v != .null else { return nil }
        return v
    }

    private static func tags(_ v: SyncValue?) -> [String] {
        guard let raw = text(v), !raw.isEmpty else { return [] }
        return raw.components(separatedBy: ",")
    }

    /// Numeric min/max over two values; a missing or null side yields the other.
    static func minValue(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue {
        pick(a, b) { $0 < $1 }
    }

    static func maxValue(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue {
        pick(a, b) { $0 > $1 }
    }

    /// The earlier of two optional dates; null only when both are.
    static func minNonNull(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue {
        minValue(nonNull(a), nonNull(b))
    }

    private static func pick(_ a: SyncValue?, _ b: SyncValue?, _ better: (Double, Double) -> Bool) -> SyncValue {
        guard let a = nonNull(a), let x = real(a) else { return nonNull(b) ?? .null }
        guard let b = nonNull(b), let y = real(b) else { return a }
        return better(y, x) ? b : a
    }

    private static func sortKey(_ v: SyncValue?) -> String {
        switch v {
        case nil, .null?: ""
        case .integer(let x)?: "=i\(x)"
        case .real(let x)?: "=r\(x.bitPattern)"
        case .text(let s)?: "=" + s
        case .blob(let d)?: "=b" + d.base64EncodedString()
        }
    }
}
