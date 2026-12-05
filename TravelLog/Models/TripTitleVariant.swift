//
//  TripTitleVariant.swift
//  TravelLog
//

import Foundation

/// One localized rendering of a trip's canonical AI-generated title.
///
/// Rows are keyed logically by `(trip, languageTag, sourceTitle)` by the
/// service layer. No unique constraint is declared because SwiftData-backed
/// CloudKit stores do not support uniqueness constraints; cross-device
/// convergence is handled deterministically by the title-variant services.
/// Every scalar is defaulted and both sides of the relationship are optional,
/// keeping the V15→V16 migration CloudKit-compatible and lightweight.
final class TripTitleVariant: PersistentModel {

    @Field var id: UUID = UUID()
    @Field var languageTag: String = ""
    @Field var title: String = ""
    @Field var sourceTitle: String = ""
    @Field var sourceRevision: UUID? = nil
    @Field var generationVersion: Int = 1
    @Field var updatedAt: Date = Date.now

    /// The trip this row belongs to (column `trip_id`).
    @Field var _tripRef: UUID? = nil
    var trip: Trip? {
        get {
            persistentBackingData.registrar.access(self, keyPath: \TripTitleVariant.trip)
            return StoreRelations.parent(of: self, id: _tripRef, as: Trip.self)
        }
        set {
            StoreRelations.setParent(
                self, to: newValue, reference: \TripTitleVariant._tripRef, relation: \TripTitleVariant.trip,
                inverse: \Trip.localizedTitles, relationName: "Trip.localizedTitles")
        }
    }

    init(
        id: UUID = UUID(),
        languageTag: String = "",
        title: String = "",
        sourceTitle: String = "",
        sourceRevision: UUID? = nil,
        generationVersion: Int = TripTitleStore.currentGenerationVersion,
        updatedAt: Date = .now,
        trip: Trip? = nil
    ) {
        self.id = id
        self.languageTag = languageTag
        self.title = title
        self.sourceTitle = sourceTitle
        self.sourceRevision = sourceRevision
        self.generationVersion = generationVersion
        self.updatedAt = updatedAt
        self.trip = trip
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<TripTitleVariant>(
        entity: "TripTitleVariant", table: "trip_title_variant",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("language_tag", \.languageTag, get: { $0._languageTag.stored }, set: { $0._languageTag.stored = $1 }),
            .field("title", \.title, get: { $0._title.stored }, set: { $0._title.stored = $1 }),
            .field("source_title", \.sourceTitle, get: { $0._sourceTitle.stored }, set: { $0._sourceTitle.stored = $1 }),
            .field("source_revision", \.sourceRevision, get: { $0._sourceRevision.stored }, set: { $0._sourceRevision.stored = $1 }),
            .field("generation_version", \.generationVersion, get: { $0._generationVersion.stored }, set: { $0._generationVersion.stored = $1 }),
            .field("updated_at", \.updatedAt, get: { $0._updatedAt.stored }, set: { $0._updatedAt.stored = $1 }),
            .toOne("trip_id", \.trip, storage: \._tripRef, get: { $0.__tripRef.stored }, set: { $0.__tripRef.stored = $1 }),
        ])
}
