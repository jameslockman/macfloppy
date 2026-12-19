import XCTest
@testable import MacFloppyApp

final class GitHubUpdateCheckerTests: XCTestCase {
    func testLatestReleaseVersionComparison() throws {
        XCTAssertTrue(try GitHubUpdateChecker.isNewerVersion("1.0.3", than: "1.0.2"))
        XCTAssertFalse(try GitHubUpdateChecker.isNewerVersion("1.0.2", than: "1.0.2"))
        XCTAssertFalse(try GitHubUpdateChecker.isNewerVersion("1.0.1", than: "1.0.2"))
        XCTAssertTrue(try GitHubUpdateChecker.isNewerVersion("v1.1", than: "1.0.9"))
    }

    func testVersionComparisonRejectsNonNumericVersions() {
        XCTAssertThrowsError(try GitHubUpdateChecker.isNewerVersion("1.0.3-beta", than: "1.0.2"))
        XCTAssertThrowsError(try GitHubUpdateChecker.isNewerVersion("1.0.3", than: ""))
    }

    func testForbiddenResponseExplainsLikelyCauseWhenGitHubProvidesNoMessage() {
        let error = GitHubUpdateCheckError.httpStatus(403, nil)

        XCTAssertTrue(error.localizedDescription.contains("rate-limited or blocked"))
    }
}
