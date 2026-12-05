import Foundation
@testable import TravelLog

extension UserDefaults {
    /// Stamps a completed iCloud import in this suite, under the scope of the
    /// account the suite last synced with (a test account when none).
    func stampCloudImport(endedAt end: Date, startedAt start: Date? = nil) {
        if string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) == nil {
            set("_test-user", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        }
        guard let scope = CloudImportStamps.currentScope(self) else { return }
        CloudImportStamps.recordImport(started: start ?? end, ended: end, scope: scope, defaults: self)
    }
}
