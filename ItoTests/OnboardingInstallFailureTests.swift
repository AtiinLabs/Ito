import XCTest
@testable import Ito

final class OnboardingInstallFailureTests: XCTestCase {
    func testChecksumMismatchGetsTheListMismatchMessage() {
        let cause = OnboardingInstallFailure.cause(for: URLError(.cannotDecodeRawData))

        XCTAssertEqual(
            cause,
            String(
                localized: "The download didn’t match the plugin list. Try again later.",
                comment: "Cause shown under a plugin that could not be installed during first-run setup, when the downloaded file did not match the checksum in the plugin list."
            )
        )
    }

    func testNetworkErrorsAreExplainedAsAConnectionProblem() {
        let codes: [URLError.Code] = [
            .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
            .cannotFindHost, .dataNotAllowed, .internationalRoamingOff
        ]
        let expected = OnboardingInstallFailure.cause(for: URLError(.notConnectedToInternet))

        XCTAssertNotNil(expected)
        for code in codes {
            XCTAssertEqual(OnboardingInstallFailure.cause(for: URLError(code)), expected, "\(code)")
        }
    }

    func testKnownInstallErrorsUseTheirOwnLocalizedDescription() {
        XCTAssertEqual(
            OnboardingInstallFailure.cause(for: PluginIncompatibility.requiresSourceUpdate),
            PluginIncompatibility.requiresSourceUpdate.message
        )
        for error in [
            RepositoryPackageInstallationError.packageUnavailable,
            .archived,
            .rollbackFailed,
            .invalidPackageIdentifier
        ] {
            XCTAssertEqual(OnboardingInstallFailure.cause(for: error), error.errorDescription)
        }
        for error in [PluginPackageInspectionError.unreadablePackage, .temporaryStorageFailed] {
            XCTAssertEqual(OnboardingInstallFailure.cause(for: error), error.errorDescription)
        }
    }

    func testUnknownErrorsHaveNoCauseAndNeverLeakTheirDescription() {
        struct Secret: LocalizedError {
            var errorDescription: String? { "https://example.test/private?token=abc" }
        }

        XCTAssertNil(OnboardingInstallFailure.cause(for: Secret()))
        XCTAssertNil(OnboardingInstallFailure.cause(for: URLError(.badServerResponse)))
        XCTAssertNil(OnboardingInstallFailure.cause(for: NSError(domain: "db", code: 1)))
    }

    func testCancellationIsNotAFailure() {
        XCTAssertEqual(
            OnboardingInstallFailure.outcome(for: CancellationError(), cancelRequested: false),
            .cancelled
        )
        XCTAssertEqual(
            OnboardingInstallFailure.outcome(for: URLError(.cancelled), cancelRequested: true),
            .cancelled
        )
    }

    func testACancelledRequestNobodyAskedForIsAFailureWithoutACause() {
        XCTAssertEqual(
            OnboardingInstallFailure.outcome(for: URLError(.cancelled), cancelRequested: false),
            .failed(cause: nil)
        )
    }

    func testOtherErrorsAreFailuresEvenWhenCancelWasRequested() {
        XCTAssertEqual(
            OnboardingInstallFailure.outcome(for: URLError(.cannotDecodeRawData), cancelRequested: true),
            .failed(cause: OnboardingInstallFailure.cause(for: URLError(.cannotDecodeRawData)))
        )
    }
}
