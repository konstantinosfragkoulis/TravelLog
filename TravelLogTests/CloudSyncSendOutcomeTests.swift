import CloudKit
import Testing
@testable import TravelLog

/// "Last synced" after a send: not over a failure only the error text
/// reports, nor while a failed record waits, unless Settings already lists
/// that record as too large or as needing an app update.
struct CloudSyncSendOutcomeTests {
    @Test("A clean send, or one whose failures all settled in it, counts")
    func cleanOrSettled() {
        #expect(CloudSyncEngine.sendSucceeded(hardFailure: false, retrying: [], pending: [], listed: []))
        #expect(CloudSyncEngine.sendSucceeded(
            hardFailure: false, retrying: ["Trip_a"], pending: ["Stay_b"], listed: []))
    }

    @Test("A failure reported only as error text, or a failed record still waiting, does not count")
    func unsettledFailures() {
        #expect(!CloudSyncEngine.sendSucceeded(hardFailure: true, retrying: [], pending: [], listed: []))
        #expect(!CloudSyncEngine.sendSucceeded(
            hardFailure: false, retrying: ["Trip_a"], pending: ["Trip_a"], listed: []))
        #expect(!CloudSyncEngine.sendSucceeded(
            hardFailure: true, retrying: ["Trip_a"], pending: ["Trip_a"], listed: ["Trip_a"]))
    }

    @Test("Records Settings lists as too large or needing an update do not hold the send")
    func listedRecordsCount() {
        #expect(CloudSyncEngine.sendSucceeded(
            hardFailure: false, retrying: ["Trip_a", "Stay_b"], pending: ["Trip_a", "Stay_b"],
            listed: ["Trip_a", "Stay_b"]))
        #expect(!CloudSyncEngine.sendSucceeded(
            hardFailure: false, retrying: ["Trip_a", "Stay_b"], pending: ["Trip_a", "Stay_b"],
            listed: ["Trip_a"]))
    }

    @Test("Only a record already sent as an asset is too large; without one the batch is retried")
    func oversizedRejection() {
        #expect(CloudSyncEngine.isOversizedRejection(.limitExceeded, carriesAsset: true))
        #expect(!CloudSyncEngine.isOversizedRejection(.limitExceeded, carriesAsset: false))
        #expect(!CloudSyncEngine.isOversizedRejection(.serverRecordChanged, carriesAsset: true))
        #expect(!CloudSyncEngine.isOversizedRejection(.quotaExceeded, carriesAsset: true))
    }
}
