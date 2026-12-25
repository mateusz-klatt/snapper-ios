import XCTest
@testable import Snapper

/// Covers ``UserRole.displayName(in:)`` — typed enum to catalog
/// localized display value mapping.
final class UserRoleDisplayNameTests: XCTestCase {

    func testAiDelegateInEnglish() {
        XCTAssertEqual(UserRole.aiDelegate.displayName(in: .en), "AI delegate")
    }

    func testAiDelegateInPolish() {
        XCTAssertEqual(UserRole.aiDelegate.displayName(in: .pl), "Delegat AI")
    }

    func testAiReviewerInEnglish() {
        XCTAssertEqual(UserRole.aiReviewer.displayName(in: .en), "AI reviewer")
    }

    func testAiReviewerInPolish() {
        XCTAssertEqual(UserRole.aiReviewer.displayName(in: .pl), "Recenzent AI")
    }

    func testAiResearcherInEnglish() {
        XCTAssertEqual(UserRole.aiResearcher.displayName(in: .en), "AI researcher")
    }

    func testAiResearcherInPolish() {
        XCTAssertEqual(UserRole.aiResearcher.displayName(in: .pl), "Badacz AI")
    }

    func testViewerInEnglish() {
        XCTAssertEqual(UserRole.viewer.displayName(in: .en), "Viewer")
    }

    func testViewerInPolish() {
        XCTAssertEqual(UserRole.viewer.displayName(in: .pl), "Obserwator")
    }

    func testAuditorInEnglish() {
        XCTAssertEqual(UserRole.auditor.displayName(in: .en), "Auditor")
    }

    func testAuditorInPolish() {
        XCTAssertEqual(UserRole.auditor.displayName(in: .pl), "Audytor")
    }

    func testOperatorRoleInEnglish() {
        XCTAssertEqual(UserRole.operatorRole.displayName(in: .en), "Operator")
    }

    func testOperatorRoleInPolish() {
        XCTAssertEqual(UserRole.operatorRole.displayName(in: .pl), "Operator")
    }

    func testAdminInEnglish() {
        XCTAssertEqual(UserRole.admin.displayName(in: .en), "Admin")
    }

    func testUnknownRoleDisplaysTheUnmodifiedRawValue() throws {
        let role = try JSONDecoder().decode(UserRole.self, from: Data("\"future_observer\"".utf8))
        XCTAssertFalse(role.isKnown)
        XCTAssertEqual(role.displayName(in: .en), "future_observer")
        XCTAssertEqual(role.displayName(in: .pl), "future_observer")
    }

    func testAdminInPolish() {
        XCTAssertEqual(UserRole.admin.displayName(in: .pl), "Administrator")
    }
}
