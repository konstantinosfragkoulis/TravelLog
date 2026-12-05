//
//  HiddenPhoto.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 12/5/26.
//

import Foundation

/// A photo the user has chosen to suppress from a specific trip.
///
/// PhotoKit's own `PHAsset.isHidden` flag toggles visibility in the *system*
/// Photos library's Hidden album — we explicitly do NOT touch that. Instead,
/// we keep our own per-trip block-list keyed by `localIdentifier`, and filter
/// matched assets at fetch time in `PhotoService.photosForTrip(_:)`.
///
/// Per-trip (not global) so that if the same photo legitimately matches two
/// different trips, hiding it from one doesn't silently hide it from both.
final class HiddenPhoto: PersistentModel {

    @Field var id: UUID = UUID()

    /// The `PHAsset.localIdentifier` of the suppressed photo. Per-device:
    /// on iCloud Photos the same photo has a different `localIdentifier` on
    /// each device. We always store this for same-device matching, and where
    /// possible we also store `cloudIdentifier` for cross-device matching.
    @Field var localIdentifier: String = ""

    /// The `PHCloudIdentifier.archivalStringValue` for the same photo — device-
    /// independent and stable across an iCloud-Photos-synced library.
    ///
    /// Optional because: (1) the user may not have iCloud Photos enabled,
    /// (2) the asset may not yet have a cloud ID at write time (resolved
    /// asynchronously in the background after hide/pin), (3) lightweight
    /// SwiftData migrations cannot back-fill non-optional fields, and
    /// (4) CloudKit requires new attributes on existing models to be
    /// optional or default-defaulted.
    ///
    /// Read path: `PhotoService.cloudToLocalCache` maps this back to *this
    /// device's* `PHAsset.localIdentifier` so the filter can match the
    /// same photo across devices.
    @Field var cloudIdentifier: String? = nil

    /// The Trip this photo was hidden from.
    @Field var tripID: UUID = UUID()

    /// When the user hid this photo (for future "recently hidden" UI).
    @Field var hiddenAt: Date = Date.now

    init(localIdentifier: String, tripID: UUID) {
        self.id = UUID()
        self.localIdentifier = localIdentifier
        self.tripID = tripID
        self.hiddenAt = .now
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<HiddenPhoto>(
        entity: "HiddenPhoto", table: "hidden_photo",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("local_identifier", \.localIdentifier, get: { $0._localIdentifier.stored }, set: { $0._localIdentifier.stored = $1 }),
            .field("cloud_identifier", \.cloudIdentifier, get: { $0._cloudIdentifier.stored }, set: { $0._cloudIdentifier.stored = $1 }),
            .field("trip_id", \.tripID, get: { $0._tripID.stored }, set: { $0._tripID.stored = $1 }),
            .field("hidden_at", \.hiddenAt, get: { $0._hiddenAt.stored }, set: { $0._hiddenAt.stored = $1 }),
        ])
}
