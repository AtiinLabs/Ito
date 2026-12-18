import XCTest

/// Choosing the app's language from Settings, from a person's side: the choice applies without a relaunch, and
/// Automatic puts the device's language back.
///
/// UI-test builds keep the in-app language choice in memory, independent of the simulator's preferences.
/// "Appearance" is the probe: its Simplified Chinese translation, 外观, is in `Localization/zh-Hans.lproj`.
final class LanguageSettingsUITests: XCTestCase {
    private static let appearanceInEnglish = "Appearance"
    private static let appearanceInChinese = "外观"

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testSettingsLanguageRowOpensTheListWithAutomaticSelected() throws {
        let app = launchOnSettings()

        openLanguageScreen(app)

        let automatic = app.buttons["languageRow.automatic"]
        XCTAssertTrue(automatic.waitForExistence(timeout: 10))
        XCTAssertTrue(automatic.isSelected, "Automatic is the language until one is chosen")
        for code in ["en", "zh-Hans", "id"] {
            XCTAssertTrue(app.buttons["languageRow.\(code)"].exists, "Every bundled language is listed: \(code)")
        }
        XCTAssertTrue(app.links["languageHelpTranslate"].exists || app.buttons["languageHelpTranslate"].exists)
    }

    @MainActor
    func testChoosingChineseChangesTheTextWithoutRelaunchAndAutomaticRestoresEnglish() throws {
        let app = launchOnSettings()
        XCTAssertTrue(app.staticTexts[Self.appearanceInEnglish].exists)

        openLanguageScreen(app)
        let chinese = app.buttons["languageRow.zh-Hans"]
        XCTAssertTrue(chinese.waitForExistence(timeout: 10))
        chinese.tap()
        XCTAssertTrue(chinese.isSelected)
        XCTAssertFalse(app.buttons["languageRow.automatic"].isSelected)

        // Leaving the screen is when the rest of the app rebuilds its text.
        leaveLanguageScreen(app)
        XCTAssertTrue(
            app.staticTexts[Self.appearanceInChinese].waitForExistence(timeout: 10),
            "Settings reads in Simplified Chinese without a relaunch"
        )
        XCTAssertFalse(app.staticTexts[Self.appearanceInEnglish].exists)
        XCTAssertTrue(app.buttons["settingsLanguageRow"].label.contains("简体中文"), "The row shows the chosen language")

        openLanguageScreen(app)
        let automatic = app.buttons["languageRow.automatic"]
        XCTAssertTrue(automatic.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["languageRow.zh-Hans"].isSelected)
        automatic.tap()
        XCTAssertTrue(automatic.isSelected)

        leaveLanguageScreen(app)
        XCTAssertTrue(
            app.staticTexts[Self.appearanceInEnglish].waitForExistence(timeout: 10),
            "Automatic follows the device, which is English for this run"
        )
        XCTAssertFalse(app.staticTexts[Self.appearanceInChinese].exists)
    }

    @MainActor
    private func launchOnSettings() -> XCUIApplication {
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage"])
        app.launch()
        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()
        XCTAssertTrue(app.staticTexts[Self.appearanceInEnglish].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func openLanguageScreen(_ app: XCUIApplication) {
        let row = app.buttons["settingsLanguageRow"]
        XCTAssertTrue(row.waitForExistence(timeout: 20), "Settings has a Language row")
        row.tap()
    }

    @MainActor
    private func leaveLanguageScreen(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
    }
}
