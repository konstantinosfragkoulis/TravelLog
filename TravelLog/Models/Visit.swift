//
//  Visit.swift
//  TravelLog
//

import Foundation

/// One evolving Core Location visit observation.
///
/// Callbacks are one visit when their arrivals lie within a few seconds and
/// their coordinates within 3,000 m (`VisitIdentity`): Core Location
/// re-estimates the arrival when it closes a visit. The recorder coalesces
/// them into one row, which keeps its first arrival.
///
/// `stayID` names the stay at the visit's place that overlaps it most
/// (`VisitStayLinks`); clustering re-points it when stays move.
///
/// `receivedAt` is the receipt time of the latest callback that created or
/// updated this row. An exact redelivery is a no-op and does not touch it.
final class Visit: PersistentModel {

    @Field var id: UUID = UUID()
    @Field var arrivalDate: Date = Date.now
    @Field var departureDate: Date? = nil
    @Field var latitude: Double = 0
    @Field var longitude: Double = 0
    @Field var horizontalAccuracy: Double = 0
    @Field var receivedAt: Date = Date.now
    @Field var stayID: UUID? = nil
    @Field var isProcessed: Bool = false

    init(
        id: UUID = UUID(),
        arrivalDate: Date = .now,
        departureDate: Date? = nil,
        latitude: Double = 0,
        longitude: Double = 0,
        horizontalAccuracy: Double = 0,
        receivedAt: Date = .now,
        stayID: UUID? = nil,
        isProcessed: Bool = false
    ) {
        self.id = id
        self.arrivalDate = arrivalDate
        self.departureDate = departureDate
        self.latitude = latitude
        self.longitude = longitude
        self.horizontalAccuracy = horizontalAccuracy
        self.receivedAt = receivedAt
        self.stayID = stayID
        self.isProcessed = isProcessed
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<Visit>(
        entity: "Visit", table: "visit",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("arrival_date", \.arrivalDate, get: { $0._arrivalDate.stored }, set: { $0._arrivalDate.stored = $1 }),
            .field("departure_date", \.departureDate, get: { $0._departureDate.stored }, set: { $0._departureDate.stored = $1 }),
            .field("latitude", \.latitude, get: { $0._latitude.stored }, set: { $0._latitude.stored = $1 }),
            .field("longitude", \.longitude, get: { $0._longitude.stored }, set: { $0._longitude.stored = $1 }),
            .field("horizontal_accuracy", \.horizontalAccuracy, get: { $0._horizontalAccuracy.stored }, set: { $0._horizontalAccuracy.stored = $1 }),
            .field("received_at", \.receivedAt, get: { $0._receivedAt.stored }, set: { $0._receivedAt.stored = $1 }),
            .field("stay_id", \.stayID, get: { $0._stayID.stored }, set: { $0._stayID.stored = $1 }),
            .field("is_processed", \.isProcessed, get: { $0._isProcessed.stored }, set: { $0._isProcessed.stored = $1 }),
        ])
}

extension Visit {
    /// The stays a closed visit ended: their end is the departure, never
    /// run on into the silence after it (`StayClusterer` skips them), so
    /// `FlightJudge` takes nothing off it. `arrivingWithin` limits the read
    /// to visits that arrived in that span.
    nonisolated static func departedStayIDs(
        arrivingWithin span: ClosedRange<Date>? = nil, in context: ModelContext
    ) throws -> Set<UUID> {
        var descriptor: FetchDescriptor<Visit>
        if let span {
            let from = span.lowerBound, to = span.upperBound
            descriptor = FetchDescriptor(predicate: #Predicate {
                $0.departureDate != nil && $0.stayID != nil && $0.arrivalDate >= from && $0.arrivalDate <= to
            })
        } else {
            descriptor = FetchDescriptor(predicate: #Predicate { $0.departureDate != nil && $0.stayID != nil })
        }
        descriptor.propertiesToFetch = [\.stayID]
        return Set(try context.fetch(descriptor).compactMap(\.stayID))
    }
}
