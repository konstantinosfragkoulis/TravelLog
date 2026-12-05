//
//  RoutinePlace.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//


import Foundation
import CoreLocation

/// A place the user visits regularly that should not be counted as a trip destination.
///
/// Examples: university, gym, office, partner's house.
/// Stays within a routine place's radius are classified as "routine" and excluded
/// from trip generation.
final class RoutinePlace: PersistentModel {

    @Field var id: UUID = UUID()

    /// User-facing label, e.g. "University" or "Gym".
    @Field var label: String = ""

    @Field var latitude: Double = 0
    @Field var longitude: Double = 0

    /// Radius in meters. Stays whose centroid falls within this radius are "routine".
    /// Default 500m - appropriate for a building or campus. See also `Home.radiusKm` (kilometers).
    @Field var radiusMeters: Double = 500

    /// Whether this routine place is currently active.
    /// Inactive places are kept for historical classification but hidden from the UI.
    @Field var isActive: Bool = true

    /// When this routine place became active.
    @Field var startedAt: Date = Date.now

    /// When this routine place was ended (due to location edit or removal).
    /// Nil means this version is current.
    @Field var endedAt: Date? = nil

    /// Whether this is the current version (not ended and still active).
    var isCurrent: Bool {
        isActive && endedAt == nil
    }

    init(
        label: String,
        latitude: Double,
        longitude: Double,
        radiusMeters: Double = 500.0,
        startedAt: Date = .now
    ) {
        self.id = UUID()
        self.label = label
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMeters = radiusMeters
        self.isActive = true
        self.startedAt = startedAt
    }

    /// Whether a given coordinate is within this routine place's radius.
    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        let placeLocation = CLLocation(latitude: latitude, longitude: longitude)
        let targetLocation = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return placeLocation.distance(from: targetLocation) <= radiusMeters
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<RoutinePlace>(
        entity: "RoutinePlace", table: "routine_place",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("label", \.label, get: { $0._label.stored }, set: { $0._label.stored = $1 }),
            .field("latitude", \.latitude, get: { $0._latitude.stored }, set: { $0._latitude.stored = $1 }),
            .field("longitude", \.longitude, get: { $0._longitude.stored }, set: { $0._longitude.stored = $1 }),
            .field("radius_meters", \.radiusMeters, get: { $0._radiusMeters.stored }, set: { $0._radiusMeters.stored = $1 }),
            .field("is_active", \.isActive, get: { $0._isActive.stored }, set: { $0._isActive.stored = $1 }),
            .field("started_at", \.startedAt, get: { $0._startedAt.stored }, set: { $0._startedAt.stored = $1 }),
            .field("ended_at", \.endedAt, get: { $0._endedAt.stored }, set: { $0._endedAt.stored = $1 }),
        ])
}
