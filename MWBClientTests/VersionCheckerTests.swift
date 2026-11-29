import XCTest
@testable import MWBClient

final class VersionCheckerTests: XCTestCase {
    @MainActor
    func testLatestReleaseUsesNumericVersionOrdering() {
        let data = Data("""
            {
                "tag_name": "v1.10.0",
                "html_url": "https://github.com/hv0905/mwb-client-macos/releases/tag/v1.10.0"
            }
            """.utf8)

        let newer = VersionChecker.releaseState(data: data, statusCode: 200, current: "1.2.0")
        guard case .updateAvailable(let version, let url) = newer else {
            return XCTFail("Expected an update")
        }
        XCTAssertEqual(version, "1.10.0")
        XCTAssertEqual(url.absoluteString, "https://github.com/hv0905/mwb-client-macos/releases/tag/v1.10.0")

        for current in ["1.10.0", "1.10.1"] {
            let result = VersionChecker.releaseState(data: data, statusCode: 200, current: current)
            guard case .upToDate = result else {
                return XCTFail("Expected \(current) to be up to date")
            }
        }
    }

    @MainActor
    func testMissingReleaseIsUpToDateAndOtherHTTPFailuresCanBeRetried() {
        let missing = VersionChecker.releaseState(data: Data(), statusCode: 404, current: "1.2.0")
        guard case .upToDate = missing else {
            return XCTFail("Expected no update when GitHub has no published release")
        }

        let unavailable = VersionChecker.releaseState(data: Data(), statusCode: 503, current: "1.2.0")
        guard case .failed = unavailable else {
            return XCTFail("Expected a failed check when GitHub is unavailable")
        }
    }

    @MainActor
    func testMalformedReleaseVersionFailsTheCheck() {
        let data = Data("""
            {
                "tag_name": "v1.3.0.invalid",
                "html_url": "https://github.com/hv0905/mwb-client-macos/releases/tag/v1.3.0.invalid"
            }
            """.utf8)
        let result = VersionChecker.releaseState(data: data, statusCode: 200, current: "1.2.0")
        guard case .failed = result else {
            return XCTFail("Expected a failed check for a malformed version")
        }
    }
}
