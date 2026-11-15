import XCTest
@testable import Tripsplit

@MainActor
final class PrivacySettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "PrivacySettingsTests"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testExistingAccountSeesLegalNoticeUntilAcknowledged() {
        let user = UUID()
        XCTAssertTrue(LegalAcceptance.needsNotice(userID: user, email: "a@example.com", defaults: defaults))
        LegalAcceptance.acknowledge(userID: user, defaults: defaults)
        XCTAssertFalse(LegalAcceptance.needsNotice(userID: user, email: "a@example.com", defaults: defaults))
        // Acknowledgement is per account, not per device.
        XCTAssertTrue(LegalAcceptance.needsNotice(userID: UUID(), email: "b@example.com", defaults: defaults))
    }

    func testSignUpAgreementIsAdoptedOnlyByThatEmail() {
        LegalAcceptance.recordSignUp(email: " New@Example.com ", defaults: defaults)
        XCTAssertTrue(LegalAcceptance.needsNotice(userID: UUID(), email: "other@example.com", defaults: defaults))
        let user = UUID()
        XCTAssertFalse(LegalAcceptance.needsNotice(userID: user, email: "new@example.com", defaults: defaults))
        // Adopted onto the account, so it no longer depends on the pending sign-up record.
        XCTAssertFalse(LegalAcceptance.needsNotice(userID: user, email: nil, defaults: defaults))
    }

    func testAccountExportIsReadableJSONWithISODates() throws {
        let export = AccountDataExport(
            exportedAt: Date(timeIntervalSince1970: 1_800_000_000),
            policyVersion: LegalDocument.privacyPolicy.version,
            account: .init(userID: "abc", email: "a@example.com"),
            profile: UserProfile(),
            privacyChoices: .init(usageMeasurementEnabled: false, cloudReceiptScanningAllowed: true,
                                  aiItineraryPlanningAllowed: false),
            blockedUserIDs: [],
            trips: [],
            feedPosts: []
        )
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = try export.write(to: directory)
        XCTAssertEqual(url.lastPathComponent, "TripSplit-data-2027-01-15.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(json["exportedAt"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual((json["account"] as? [String: Any])?["email"] as? String, "a@example.com")
        XCTAssertEqual((json["privacyChoices"] as? [String: Any])?["cloudReceiptScanningAllowed"] as? Bool, true)
        XCTAssertNotNil(json["profile"])
    }
}
