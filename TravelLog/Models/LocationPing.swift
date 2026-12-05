//
//  LocationPing.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//

import Foundation

/// The immutable ground truth for all location data.
///
/// Each record represents a single Significant Location Change event from iOS.
/// These are never modified after creation (except for retry-geocoding nil fields).
/// All higher-level constructs (Stays, Trips) are derived from these pings.
final class LocationPing: PersistentModel {

    @Field var id: UUID = UUID()

    /// When iOS delivered this location update.
    @Field var timestamp: Date = Date.now

    /// WGS84 coordinates from `CLLocation`.
    @Field var latitude: Double = 0
    @Field var longitude: Double = 0

    /// Horizontal accuracy in meters. Useful for filtering garbage readings.
    @Field var horizontalAccuracy: Double = 0

    // MARK: - V13 Altitude

    /// Altitude in meters above mean sea level, as reported by `CLLocation`
    /// (live SLC) or the photo's EXIF GPS (`PHAsset.location`). The honest
    /// aerial-vs-surface signal: a cruise-altitude fix reads ~9–12 km, ground
    /// reads near local elevation, sea level ~0. `nil` for rows captured before
    /// V13 (the value was discarded at ingest then) and for fixes that carried
    /// no altitude. **Always read together with `verticalAccuracy`** — a
    /// negative `verticalAccuracy` means this altitude is invalid (cell/Wi-Fi
    /// fix with no GPS lock), not a real height. Added in V13.
    @Field var altitude: Double? = nil

    /// Vertical accuracy in meters (1σ) for `altitude`. Negative ⇒ the altitude
    /// reading is invalid and must not be trusted (the device had no usable
    /// vertical fix). `nil` for pre-V13 rows. Added in V13.
    @Field var verticalAccuracy: Double? = nil

    /// Hex string of the H3 cell index at resolution 6 (~36 km² per hex).
    @Field var h3IndexRes6: String = ""

    // MARK: - Reverse Geocoded Fields
    // All geocoding is done with Locale "en_US" for consistency.
    // These may be nil if geocoding failed (network error, rate limit).

    @Field var locality: String? = nil
    @Field var subLocality: String? = nil
    @Field var administrativeArea: String? = nil
    @Field var country: String? = nil
    @Field var isoCountryCode: String? = nil

    /// Whether geocoding succeeded for this ping.
    @Field var isGeocoded: Bool = false

    /// Whether this ping has been incorporated into a Stay by the clustering pipeline.
    @Field var isProcessed: Bool = false

    /// Provenance of this ping. Defaults to `"liveSLC"` so V7→V8 lightweight
    /// migration backfills every pre-existing row to the live-tracking source.
    /// Use the `source` computed property below for type-safe access. Added in V8.
    @Field var sourceRaw: String = DataSource.liveSLC.rawValue

    /// Type-safe accessor for `sourceRaw`. Reads via `DataSource.decode` so an
    /// unknown raw value (from a future schema) falls back to `.liveSLC`
    /// rather than crashing.
    var source: DataSource {
        get { DataSource.decode(sourceRaw) }
        set { sourceRaw = newValue.rawValue }
    }

    init(
        timestamp: Date,
        latitude: Double,
        longitude: Double,
        horizontalAccuracy: Double,
        h3IndexRes6: String,
        altitude: Double? = nil,
        verticalAccuracy: Double? = nil,
        source: DataSource = .liveSLC
    ) {
        self.id = UUID()
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.horizontalAccuracy = horizontalAccuracy
        self.h3IndexRes6 = h3IndexRes6
        self.altitude = altitude
        self.verticalAccuracy = verticalAccuracy
        self.isGeocoded = false
        self.isProcessed = false
        self.sourceRaw = source.rawValue
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<LocationPing>(
        entity: "LocationPing", table: "location_ping",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("timestamp", \.timestamp, get: { $0._timestamp.stored }, set: { $0._timestamp.stored = $1 }),
            .field("latitude", \.latitude, get: { $0._latitude.stored }, set: { $0._latitude.stored = $1 }),
            .field("longitude", \.longitude, get: { $0._longitude.stored }, set: { $0._longitude.stored = $1 }),
            .field("horizontal_accuracy", \.horizontalAccuracy, get: { $0._horizontalAccuracy.stored }, set: { $0._horizontalAccuracy.stored = $1 }),
            .field("altitude", \.altitude, get: { $0._altitude.stored }, set: { $0._altitude.stored = $1 }),
            .field("vertical_accuracy", \.verticalAccuracy, get: { $0._verticalAccuracy.stored }, set: { $0._verticalAccuracy.stored = $1 }),
            .field("h3_index_res6", \.h3IndexRes6, get: { $0._h3IndexRes6.stored }, set: { $0._h3IndexRes6.stored = $1 }),
            .field("locality", \.locality, get: { $0._locality.stored }, set: { $0._locality.stored = $1 }),
            .field("sub_locality", \.subLocality, get: { $0._subLocality.stored }, set: { $0._subLocality.stored = $1 }),
            .field("administrative_area", \.administrativeArea, get: { $0._administrativeArea.stored }, set: { $0._administrativeArea.stored = $1 }),
            .field("country", \.country, get: { $0._country.stored }, set: { $0._country.stored = $1 }),
            .field("iso_country_code", \.isoCountryCode, get: { $0._isoCountryCode.stored }, set: { $0._isoCountryCode.stored = $1 }),
            .field("is_geocoded", \.isGeocoded, get: { $0._isGeocoded.stored }, set: { $0._isGeocoded.stored = $1 }),
            .field("is_processed", \.isProcessed, get: { $0._isProcessed.stored }, set: { $0._isProcessed.stored = $1 }),
            .field("source_raw", \.sourceRaw, get: { $0._sourceRaw.stored }, set: { $0._sourceRaw.stored = $1 }),
        ])
}
