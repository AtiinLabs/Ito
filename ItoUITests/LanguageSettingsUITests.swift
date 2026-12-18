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
        // Wide windows show Language beside the category list; narrow ones push it over the list.
        let isSplit = app.buttons["settingsLanguageRow"].exists
        chinese.tap()
        XCTAssertTrue(chinese.isSelected)
        XCTAssertFalse(app.buttons["languageRow.automatic"].isSelected)

        if isSplit {
            // Beside the list nothing is torn down, so the window changes at once and Language stays open.
            XCTAssertTrue(app.staticTexts[Self.appearanceInChinese].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["languageRow.zh-Hans"].isSelected, "Language stays open, still on Chinese")
        } else {
            // A pushed screen applies the change when the person leaves it.
            XCTAssertFalse(app.staticTexts[Self.appearanceInChinese].exists)
            leaveLanguageScreen(app)
        }
        XCTAssertTrue(
            app.staticTexts[Self.appearanceInChinese].waitForExistence(timeout: 10),
            "Settings reads in Simplified Chinese without a relaunch"
        )
        XCTAssertFalse(app.staticTexts[Self.appearanceInEnglish].exists)
        XCTAssertTrue(app.buttons["settingsLanguageRow"].label.contains("简体中文"), "The row shows the chosen language")

        if !isSplit { openLanguageScreen(app) }
        let automatic = app.buttons["languageRow.automatic"]
        XCTAssertTrue(automatic.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["languageRow.zh-Hans"].isSelected)
        automatic.tap()
        XCTAssertTrue(automatic.isSelected)

        if !isSplit { leaveLanguageScreen(app) }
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
        // A tab bar button on iPhone; a plain button in the floating tab bar on wider windows.
        let inTabBar = app.tabBars.buttons["Settings"]
        let plain = app.buttons["Settings"]
        let appeared = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in inTabBar.exists || plain.exists },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [appeared], timeout: 20), .completed)
        (inTabBar.exists ? inTabBar : plain.firstMatch).tap()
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
        // The navigation bar's back button, or the floating one beside the side tab bar on the Duo.
        let inBar = app.navigationBars.buttons.element(boundBy: 0)
        let floating = app.buttons["BackButton"]
        let appeared = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in inBar.exists || floating.exists },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [appeared], timeout: 10), .completed)
        (inBar.exists ? inBar : floating).tap()
    }
}
