import XCTest

final class OnboardingUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testWelcomeChoiceSelectionAndSkip() {
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-onboarding"])
        app.launch()
        XCTAssertTrue(app.staticTexts["Welcome to Ito"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["onboarding-restore"].exists)
        XCTAssertTrue(app.buttons["onboarding-language-button"].exists)
        app.buttons["onboarding-primary"].tap()
        let first = app.buttons["onboarding-plugin-ui.test.available"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.label.contains("Read and watch from your own server."))
        XCTAssertTrue(app.buttons["onboarding-plugin-ui.test.second"].label.contains("Manga"))
        XCTAssertFalse(app.buttons["onboarding-primary"].isEnabled)
        first.tap()
        XCTAssertTrue(first.isSelected)
        XCTAssertTrue(app.buttons["onboarding-primary"].isEnabled)
        XCTAssertEqual(app.buttons["onboarding-primary"].label, "Install Available Fixture")
        app.buttons["onboarding-skip"].tap()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.tabBars.buttons["Library"].isSelected)
    }

    @MainActor
    func testRelaunchResumesAtChooseInsteadOfWelcome() {
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-onboarding"])
        app.launch()
        XCTAssertTrue(app.buttons["onboarding-primary"].waitForExistence(timeout: 20))
        app.buttons["onboarding-primary"].tap()
        XCTAssertTrue(app.buttons["onboarding-plugin-ui.test.available"].waitForExistence(timeout: 10))
        app.terminate()
        let resumed = XCUIApplication.english(arguments: ["--ui-test-onboarding"])
        resumed.launch()
        XCTAssertTrue(resumed.staticTexts["Choose a Plugin"].waitForExistence(timeout: 20))
        XCTAssertFalse(resumed.staticTexts["Welcome to Ito"].exists)
    }

    @MainActor
    func testOrdinaryFixturesDoNotShowOnboarding() {
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage"])
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Welcome to Ito"].exists)
    }

    @MainActor
    func testLanguageChangesWhileTheOnboardingPickerIsOpen() {
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-onboarding"])
        app.launch()
        let language = app.buttons["onboarding-language-button"]
        XCTAssertTrue(language.waitForExistence(timeout: 20))
        language.tap()

        let chinese = app.buttons["languageRow.zh-Hans"]
        XCTAssertTrue(chinese.waitForExistence(timeout: 10))
        chinese.tap()
        XCTAssertTrue(chinese.isSelected)
        XCTAssertTrue(app.buttons["languageRow.automatic"].label.contains("自动"))
        let done = app.buttons["languageSheetDone"]
        XCTAssertEqual(done.label, "完成")
        done.tap()
        XCTAssertEqual(app.buttons["onboarding-primary"].label, "继续")
    }

    @MainActor
    func testLandscapeKeepsPluginsAndSkipReachable() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-onboarding"])
        app.launch()
        let title = app.staticTexts["Choose a Plugin"]
        let primary = app.buttons["onboarding-primary"]
        let firstVisibleControl = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in title.exists || primary.exists },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [firstVisibleControl], timeout: 20), .completed)
        if !title.exists {
            primary.tap()
        }
        XCTAssertTrue(app.buttons["onboarding-plugin-ui.test.available"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["onboarding-skip"].isHittable)

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Onboarding landscape"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        app.buttons["onboarding-skip"].tap()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 10))
    }
}
