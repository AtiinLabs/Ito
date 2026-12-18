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

        XCTAssertTrue(app.staticTexts["Connect a Tracker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["onboarding-tracker-anilist"].exists)
        let signIn = app.buttons["onboarding-tracker-sign-in-anilist"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        XCTAssertTrue(signIn.isHittable, "Sign In fits on screen beside the tracker name")
        let trackers = XCTAttachment(screenshot: app.screenshot())
        trackers.name = "Onboarding trackers"
        trackers.lifetime = .keepAlways
        add(trackers)
        XCTAssertFalse(app.buttons["onboarding-trackers-continue"].isEnabled, "Continue waits for a connected tracker")
        XCTAssertFalse(app.buttons["onboarding-back"].exists, "The plugin step is behind")
        app.buttons["onboarding-skip"].tap()
        XCTAssertTrue(waitForLibraryTab(in: app))
    }

    /// The Library tab: in the tab bar on iPhone, a plain button in the floating tab bar on wider windows.
    @MainActor
    private func waitForLibraryTab(in app: XCUIApplication, timeout: TimeInterval = 10) -> Bool {
        let inTabBar = app.tabBars.buttons["Library"]
        let plain = app.buttons["Library"]
        let appeared = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in inTabBar.exists || plain.exists },
            object: nil
        )
        return XCTWaiter.wait(for: [appeared], timeout: timeout) == .completed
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
        XCTAssertTrue(waitForLibraryTab(in: app, timeout: 20))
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
        XCTAssertTrue(app.staticTexts["Connect a Tracker"].waitForExistence(timeout: 10))
        let trackers = XCTAttachment(screenshot: app.screenshot())
        trackers.name = "Onboarding trackers landscape"
        trackers.lifetime = .keepAlways
        add(trackers)
        app.buttons["onboarding-skip"].tap()
        XCTAssertTrue(waitForLibraryTab(in: app))
    }
}
