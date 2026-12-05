//
//  PinnedPhoto.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 12/5/26.
//

import Foundation

/// A photo the user has pinned to the top of a specific trip.
///
/// Mirrors `HiddenPhoto` in shape (per-trip, keyed by `PHAsset.localIdentifier`)
/// but with the opposite effect: pinned photos surface in a new "Pinned"
/// section at the top of the trip's photo UI. They still appear in their
/// normal stay grouping below — pinning is additive promotion, not filtering.
///
/// Per-trip (not global) so that a photo pinned in Trip A leaves it un-pinned
/// in Trip B even if it also matches there.
final class PinnedPhoto: PersistentModel {

    @Field var id: UUID = UUID()

    /// The `PHAsset.localIdentifier` of the pinned photo. Per-device:
    /// on iCloud Photos the same photo has a different `localIdentifier`
    /// on each device. See `HiddenPhoto.localIdentifier` for full details.
    @Field var localIdentifier: String = ""

    /// The `PHCloudIdentifier.archivalStringValue` for the same photo — device-
    /// independent and stable across an iCloud-Photos-synced library.
    /// Resolved asynchronously after pin; optional for the same reasons
    /// documented on `HiddenPhoto.cloudIdentifier`.
    @Field var cloudIdentifier: String? = nil

    /// The Trip this photo is pinned within.
    @Field var tripID: UUID = UUID()

    /// When the user pinned this photo (for sorting "recently pinned" if needed).
    @Field var pinnedAt: Date = Date.now

    init(localIdentifier: String, tripID: UUID) {
        self.id = UUID()
        self.localIdentifier = localIdentifier
        self.tripID = tripID
        self.pinnedAt = .now
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<PinnedPhoto>(
        entity: "PinnedPhoto", table: "pinned_photo",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("local_identifier", \.localIdentifier, get: { $0._localIdentifier.stored }, set: { $0._localIdentifier.stored = $1 }),
            .field("cloud_identifier", \.cloudIdentifier, get: { $0._cloudIdentifier.stored }, set: { $0._cloudIdentifier.stored = $1 }),
            .field("trip_id", \.tripID, get: { $0._tripID.stored }, set: { $0._tripID.stored = $1 }),
            .field("pinned_at", \.pinnedAt, get: { $0._pinnedAt.stored }, set: { $0._pinnedAt.stored = $1 }),
        ])
}
