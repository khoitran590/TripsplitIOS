import XCTest
@testable import Tripsplit

/// Sign-out purges the local trip cache, so it must refuse to report "flushed" while
/// a failed save means the cloud is missing changes.
@MainActor
final class SignOutFlushTests: XCTestCase {
    func testFlushSucceedsWhenNothingIsPending() async throws {
        let store = TripStore()
        // Pending deletions persist in UserDefaults, which the host app may have left behind.
        try XCTSkipUnless(store.pendingDeletions.isEmpty)
        let flushed = await store.flushPendingChanges()
        XCTAssertTrue(flushed)
    }

    func testFlushFailsAfterFailedSaveWithoutSession() async {
        let store = TripStore()
        store.syncState = .failed
        let flushed = await store.flushPendingChanges()
        XCTAssertFalse(flushed)
        XCTAssertEqual(store.syncState, .failed)
    }

    /// Search history is stored device-wide, so sign-out must clear it or the next
    /// account on this device would see the previous user's searches.
    func testPurgeClearsSearchHistory() async {
        let defaults = UserDefaults.standard
        for key in TripStore.searchHistoryKeys { defaults.set(Data([1]), forKey: key) }
        await TripStore().purgeLocalData(for: UUID())
        for key in TripStore.searchHistoryKeys {
            XCTAssertNil(defaults.object(forKey: key), "\(key) survived sign-out")
        }
    }
}
