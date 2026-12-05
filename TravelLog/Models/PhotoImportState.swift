//
//  PhotoImportState.swift
//  TravelLog
//

import Foundation

/// Singleton-style state record tracking the user's photo-library import.
///
/// Pings, acceptance counts and completed-date checkpoints commit together.
/// Incomplete timestamp cohorts replay after interruption; their processed
/// count is committed only when the whole cohort has been examined.
///
/// One row at steady state. Synced so a second device sees "import in
/// progress on another device" and can disable its own Start button. It
/// syncs as a singleton record: every device's row is that one record, and
/// `SyncMerge.photoImportState` keeps one whole session of two copies.
///
/// Added in V8.
final class PhotoImportState: PersistentModel {

    @Field var id: UUID = UUID()

    /// Writer generation: refreshed for each start or resume invocation.
    @Field var startedAt: Date = Date.now

    /// When it finished cleanly. Nil while running, paused, or after a crash.
    @Field var completedAt: Date? = nil

    /// Backs `ImportStatus`. Stored as `String` for the same reasons as
    /// `LocationPing.sourceRaw` (see DataSource.swift).
    @Field var statusRaw: String = ImportStatus.idle.rawValue

    /// Best-effort estimate of the total `PHAsset` count at start. Used by
    /// the BG task's `NSProgress.totalUnitCount` and the Live-Activity-less
    /// system progress UI. May drift if the library changes during the scan.
    @Field var totalAssetCount: Int = 0

    /// Assets in fully examined timestamp cohorts, including rejected and
    /// deduped assets. Progress can pause while a large cohort is incomplete.
    /// Legacy checkpoints retain their historical, approximate counts.
    @Field var processedAssetCount: Int = 0

    /// Committed new pings, including those in an unfinished date cohort.
    /// This can exceed processedAssetCount until that cohort completes.
    @Field var acceptedPingCount: Int = 0

    /// Latest fully examined creation-date cohort when the identifier is nil.
    /// A nonnil identifier marks a legacy partial cohort to replay inclusively.
    @Field var watermarkCreationDate: Date? = nil

    /// Legacy boundary identifier. Cleared after its entire date cohort has
    /// replayed; new checkpoints leave this nil. That replay preserves the
    /// historical processed count because the previously counted subset is
    /// unknowable. No identifier ordering or encoded cursor is persisted.
    @Field var watermarkLocalIdentifier: String? = nil

    /// Last human-readable error message. Nil on success. Surfaced in the
    /// launch banner and the Settings row.
    @Field var lastError: String? = nil

    /// Bumped on every checkpoint.
    ///   - `RootView` shows the recovery banner when a `.running` row's
    ///     `lastUpdated > 60s` ago (heuristic that the BG task died).
    ///   - `SettingsView` shows "Import in progress on another device" only
    ///     when another device's row was updated within the last 90 seconds.
    ///   - `SyncMerge.photoImportState` keeps the copy with the newer
    ///     `startedAt` writer generation and, within one generation, the
    ///     newer `lastUpdated`.
    ///   - `PhotoImportService.fetchState()` takes the smallest
    ///     `id.uuidString` if a store ever holds more than one row.
    @Field var lastUpdated: Date = Date.now

    /// Set by the cancel button. Observed by the import loop at every batch
    /// boundary; the loop checkpoints and exits cleanly on `true`.
    @Field var cancelRequested: Bool = false

    /// Identifier of the device that wrote this row. Used by other devices'
    /// Settings UI to display "Import in progress on another device" when
    /// `statusRaw == "running"` and `originDeviceID != ours`. Resume and
    /// restart transfer ownership to the resuming device once the previous
    /// owner's row has stopped updating for 90 s. Best-effort —
    /// `UIDevice.identifierForVendor` can rotate when the user reinstalls.
    @Field var originDeviceID: String = ""

    init(originDeviceID: String) {
        self.id = UUID()
        self.startedAt = .now
        self.statusRaw = ImportStatus.idle.rawValue
        self.lastUpdated = .now
        self.originDeviceID = originDeviceID
    }

    func canResume(onDeviceID deviceID: String) -> Bool {
        originDeviceID == deviceID
            && (status == .running || status == .paused || status == .failed)
    }

    /// Type-safe accessor for `statusRaw`. Unknown raw values fall back to
    /// `.idle` so a row written by a future build doesn't crash today's UI.
    var status: ImportStatus {
        get { ImportStatus(rawValue: statusRaw) ?? .idle }
        set { statusRaw = newValue.rawValue }
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<PhotoImportState>(
        entity: "PhotoImportState", table: "photo_import_state",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("started_at", \.startedAt, get: { $0._startedAt.stored }, set: { $0._startedAt.stored = $1 }),
            .field("completed_at", \.completedAt, get: { $0._completedAt.stored }, set: { $0._completedAt.stored = $1 }),
            .field("status_raw", \.statusRaw, get: { $0._statusRaw.stored }, set: { $0._statusRaw.stored = $1 }),
            .field("total_asset_count", \.totalAssetCount, get: { $0._totalAssetCount.stored }, set: { $0._totalAssetCount.stored = $1 }),
            .field("processed_asset_count", \.processedAssetCount, get: { $0._processedAssetCount.stored }, set: { $0._processedAssetCount.stored = $1 }),
            .field("accepted_ping_count", \.acceptedPingCount, get: { $0._acceptedPingCount.stored }, set: { $0._acceptedPingCount.stored = $1 }),
            .field("watermark_creation_date", \.watermarkCreationDate, get: { $0._watermarkCreationDate.stored }, set: { $0._watermarkCreationDate.stored = $1 }),
            .field("watermark_local_identifier", \.watermarkLocalIdentifier, get: { $0._watermarkLocalIdentifier.stored }, set: { $0._watermarkLocalIdentifier.stored = $1 }),
            .field("last_error", \.lastError, get: { $0._lastError.stored }, set: { $0._lastError.stored = $1 }),
            .field("last_updated", \.lastUpdated, get: { $0._lastUpdated.stored }, set: { $0._lastUpdated.stored = $1 }),
            .field("cancel_requested", \.cancelRequested, get: { $0._cancelRequested.stored }, set: { $0._cancelRequested.stored = $1 }),
            .field("origin_device_id", \.originDeviceID, get: { $0._originDeviceID.stored }, set: { $0._originDeviceID.stored = $1 }),
        ])
}

// MARK: - ImportStatus

/// Lifecycle states for a photo-library import. Persisted via
/// `PhotoImportState.statusRaw`.
enum ImportStatus: String, Codable, CaseIterable, Sendable {
    /// No import has started, or the previous one was discarded.
    case idle = "idle"

    /// A `BGContinuedProcessingTask` is currently working (or was, before a
    /// crash or force-quit; see `PhotoImportService` recovery).
    case running = "running"

    /// Cleanly paused via `BGContinuedProcessingTask.expirationHandler`.
    /// The watermark is valid; calling `resume()` continues from it.
    case paused = "paused"

    /// All assets walked, all stays clustered, post-processing done.
    case completed = "completed"

    /// Unrecoverable error during the run. `lastError` carries detail.
    case failed = "failed"

    /// User-initiated cancellation. Watermark may still be valid (for a
    /// future fresh-start re-scan) but `resume()` is not offered.
    case cancelled = "cancelled"
}
