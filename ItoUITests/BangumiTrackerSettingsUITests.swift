import XCTest

final class BangumiTrackerSettingsUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testPATOnlySignInCanBeOpenedAndCancelledWithoutRetainingTheTokenDraft() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-backup-wipe"])
        app.launch()
        XCTAssertTrue(app.staticTexts["Disposable Backup Fixture"].waitForExistence(timeout: 30))
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let trackers = app.buttons["Trackers"]
        XCTAssertTrue(trackers.waitForExistence(timeout: 5))
        trackers.tap()

        let providerList = app.descendants(matching: .any)["trackerSettingsList"].firstMatch
        XCTAssertTrue(providerList.waitForExistence(timeout: 5))
        providerList.swipeUp()
        let openTokenSheet = app.buttons["trackerTokenSignIn-bangumi"]
        XCTAssertTrue(openTokenSheet.waitForExistence(timeout: 5))
        if !openTokenSheet.isHittable { providerList.swipeUp() }
        XCTAssertFalse(app.buttons["Sign In with Bangumi"].exists)
        openTokenSheet.tap()

        let tokenField = app.secureTextFields["Personal Access Token"]
        XCTAssertTrue(tokenField.waitForExistence(timeout: 5))
        let signIn = app.buttons["Sign In"]
        XCTAssertFalse(signIn.isEnabled)
        XCTAssertTrue(app.descendants(matching: .any)["Create a Token on Bangumi"].exists)
        tokenField.tap()
        tokenField.typeText("synthetic-unsaved-token")
        XCTAssertTrue(signIn.isEnabled)
        app.buttons["Cancel"].tap()

        XCTAssertTrue(openTokenSheet.waitForExistence(timeout: 5))
        openTokenSheet.tap()
        XCTAssertTrue(tokenField.waitForExistence(timeout: 5))
        XCTAssertFalse(signIn.isEnabled, "A cancelled token draft must not survive opening a new sign-in sheet.")
        XCTAssertTrue(app.staticTexts[
            "Create a token that can read and update your Bangumi collection. Paste it here, and renew it on Bangumi when it expires."
        ].exists)
    }
}
