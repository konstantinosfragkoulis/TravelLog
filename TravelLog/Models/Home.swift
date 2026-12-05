//
//  Home.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//


import Foundation
import CoreLocation

/// Represents a home location.
///
/// The app uses a radius-based approach: any stay whose centroid falls within
/// `radiusKm` of the home coordinate is classified as "home."
///
/// When a user relocates, the previous Home's `endedAt` is set and a new Home is created.
/// Past trips are evaluated against whichever Home was active at the time of the trip.
final class Home: PersistentModel {

    @Field var id: UUID = UUID()

    /// User-facing label, e.g. "Athens Home" or "London Flat".
    @Field var label: String = ""

    @Field var latitude: Double = 0
    @Field var longitude: Double = 0

    /// Radius in kilometers. Any stay within this radius is classified as "home".
    /// Default 25 km - covers a typical metropolitan area. See also `RoutinePlace.radiusMeters` (meters).
    @Field var radiusKm: Double = 25

    /// Reverse-geocoded metadata for display purposes.
    @Field var locality: String? = nil
    @Field var administrativeArea: String? = nil
    @Field var country: String? = nil
    @Field var isoCountryCode: String? = nil

    /// When the user started living here.
    @Field var startedAt: Date = Date.now

    /// When the user moved away. Nil means this is the current home.
    @Field var endedAt: Date? = nil

    /// Convenience flag derived from `endedAt`.
    var isCurrent: Bool {
        endedAt == nil
    }

    /// User-facing label for an unnamed default home. A stored non-empty
    /// label, including the legacy "Home" value, remains user data.
    func displayLabel(locale: Locale = AppLanguagePreference.currentLocale()) -> String {
        guard label.isEmpty else { return label }
        return localizedRendererString(
            localized: "home.place.default-label",
            defaultValue: "Home",
            bundle: nil,
            locale: locale)
    }

    init(
        label: String,
        latitude: Double,
        longitude: Double,
        radiusKm: Double = 25.0,
        startedAt: Date = .now
    ) {
        self.id = UUID()
        self.label = label
        self.latitude = latitude
        self.longitude = longitude
        self.radiusKm = radiusKm
        self.startedAt = startedAt
    }

    /// Returns the distance in kilometers from this home to a given coordinate.
    func distanceKm(to coordinate: CLLocationCoordinate2D) -> Double {
        let homeLocation = CLLocation(latitude: latitude, longitude: longitude)
        let targetLocation = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return homeLocation.distance(from: targetLocation) / 1000.0
    }

    /// Whether a given coordinate is within this home's radius.
    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        distanceKm(to: coordinate) <= radiusKm
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<Home>(
        entity: "Home", table: "home",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("label", \.label, get: { $0._label.stored }, set: { $0._label.stored = $1 }),
            .field("latitude", \.latitude, get: { $0._latitude.stored }, set: { $0._latitude.stored = $1 }),
            .field("longitude", \.longitude, get: { $0._longitude.stored }, set: { $0._longitude.stored = $1 }),
            .field("radius_km", \.radiusKm, get: { $0._radiusKm.stored }, set: { $0._radiusKm.stored = $1 }),
            .field("locality", \.locality, get: { $0._locality.stored }, set: { $0._locality.stored = $1 }),
            .field("administrative_area", \.administrativeArea, get: { $0._administrativeArea.stored }, set: { $0._administrativeArea.stored = $1 }),
            .field("country", \.country, get: { $0._country.stored }, set: { $0._country.stored = $1 }),
            .field("iso_country_code", \.isoCountryCode, get: { $0._isoCountryCode.stored }, set: { $0._isoCountryCode.stored = $1 }),
            .field("started_at", \.startedAt, get: { $0._startedAt.stored }, set: { $0._startedAt.stored = $1 }),
            .field("ended_at", \.endedAt, get: { $0._endedAt.stored }, set: { $0._endedAt.stored = $1 }),
        ])
}
