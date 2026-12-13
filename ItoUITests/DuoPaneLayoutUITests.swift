import XCTest

final class DuoPaneLayoutUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLibrarySearchAfterRelaunchInTabbedLayout() {
        verifyTabbedLibrarySearch(orientation: .portrait)
    }

    @MainActor
    func testLibrarySearchAfterRelaunchInTabbedSplitLayout() {
        verifyTabbedLibrarySearch(orientation: .landscapeLeft)
    }

    @MainActor
    private func verifyTabbedLibrarySearch(orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-backup-wipe"])
        app.launch()
        let item = app.staticTexts["Disposable Backup Fixture"]
        XCTAssertTrue(item.waitForExistence(timeout: 30))
        app.buttons["Switch to tabbed layout"].tap()
        XCTAssertTrue(app.buttons["Switch to sectioned layout"].exists)

        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-test-reset-storage" }
        app.launch()
        XCTAssertTrue(item.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["Switch to sectioned layout"].exists, "The app should cold-launch with the category pills")

        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "Search should be available without switching layouts")
        XCTAssertTrue(search.isHittable)
        search.tap()
        search.typeText("No matching series")
        XCTAssertTrue(app.staticTexts["No Results"].waitForExistence(timeout: 5))
        XCTAssertFalse(item.exists)
    }

    @MainActor
    func testUnfoldedLandscapeSplitLayoutAndLibraryDetailToggle() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication.english(arguments: [
            "--ui-test-reset-storage",
            "--ui-test-backup-wipe"
        ])
        app.launch()

        let fixtureItem = app.staticTexts["Disposable Backup Fixture"]
        XCTAssertTrue(fixtureItem.waitForExistence(timeout: 30))

        let grid = app.scrollViews["librarySeriesScroll"]
        let emptyDetail = app.descendants(matching: .any)["paneEmptyDetail"]
        XCTAssertTrue(emptyDetail.waitForExistence(timeout: 5))
        XCTAssertTrue(grid.exists)
        let expandLibrary = app.buttons["Hide Details"]
        XCTAssertTrue(expandLibrary.waitForExistence(timeout: 5))
        // The placeholder is centered in the second of two equally wide panes.
        // Its accessibility frame wraps the label, so measure its center, not its leading edge.
        XCTAssertEqual(emptyDetail.frame.midX, grid.frame.minX + 1.5 * grid.frame.width + 0.5, accuracy: 3)
        let splitListWidth = grid.frame.width
        let toggleFrame = expandLibrary.frame
        XCTAssertGreaterThan(toggleFrame.midX, emptyDetail.frame.midX, "The control belongs to the right edge")
        XCTAssertEqual(toggleFrame.midX, app.buttons["Settings"].frame.midX, accuracy: 4, "Align with the tab rail")
        attachScreenshot(of: app, named: "01-library-split")

        XCTAssertFalse(app.buttons["Hide List"].exists)
        expandLibrary.tap()

        let showDetailsButton = app.buttons["Show Details"]
        XCTAssertTrue(showDetailsButton.waitForExistence(timeout: 5))
        XCTAssertEqual(showDetailsButton.frame.midX, toggleFrame.midX, accuracy: 3)
        XCTAssertEqual(showDetailsButton.frame.midY, toggleFrame.midY, accuracy: 3)
        XCTAssertGreaterThan(grid.frame.width, splitListWidth * 1.5, "The toggle must expand the list, not the detail")
        XCTAssertTrue(fixtureItem.isHittable)
        attachScreenshot(of: app, named: "02-library-list-only")

        showDetailsButton.tap()
        XCTAssertTrue(emptyDetail.waitForExistence(timeout: 5))
        XCTAssertTrue(expandLibrary.waitForExistence(timeout: 5))
        XCTAssertEqual(grid.frame.width, splitListWidth, accuracy: 3)
        XCTAssertTrue(expandLibrary.isHittable, "Returning to split view must restore the expand control")
        XCTAssertEqual(expandLibrary.frame.midX, toggleFrame.midX, accuracy: 3)
        expandLibrary.tap()
        XCTAssertGreaterThan(grid.frame.width, splitListWidth * 1.5)

        fixtureItem.tap()
        let detail = app.staticTexts["Couldn't Load Saved Item"]
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        XCTAssertLessThan(detail.frame.midX, splitListWidth * 1.2, "The detail should open full width")
        XCTAssertTrue(showDetailsButton.isHittable)
        XCTAssertFalse(expandLibrary.exists)
        attachScreenshot(of: app, named: "03-library-full-width-detail")

        let back = app.buttons["BackButton"]
        XCTAssertTrue(back.isHittable)
        XCTAssertGreaterThan(showDetailsButton.frame.minY, back.frame.maxY, "The layout control must not cover Back")
        back.tap()
        XCTAssertTrue(fixtureItem.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(grid.frame.width, splitListWidth * 1.5, "Back should return to the full-width Library")

        fixtureItem.tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 5), "The same series can open again after Back")
        showDetailsButton.tap()
        XCTAssertTrue(fixtureItem.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(detail.frame.midX, splitListWidth * 1.2, "Only the explicit toggle restores split view")
        XCTAssertEqual(grid.frame.width, splitListWidth, accuracy: 3)

        expandLibrary.tap()
        XCTAssertTrue(fixtureItem.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(grid.frame.width, splitListWidth * 1.5, "Expanding from split view opens the full-width list")

        tapTab("Browse", in: app)
        XCTAssertTrue(emptyDetail.waitForExistence(timeout: 10))
        attachScreenshot(of: app, named: "04-browse-split")

        tapTab("Settings", in: app)
        XCTAssertTrue(emptyDetail.waitForExistence(timeout: 10))
        attachScreenshot(of: app, named: "05-settings-split")

        tapTab("Discover", in: app)
        XCTAssertTrue(app.navigationBars["Discover"].waitForExistence(timeout: 10))
        attachScreenshot(of: app, named: "06-discover")

        tapTab("Search", in: app)
        XCTAssertTrue(app.navigationBars["Search"].waitForExistence(timeout: 10))
        attachScreenshot(of: app, named: "07-search")
    }

    @MainActor
    private func tapTab(_ title: String, in app: XCUIApplication) {
        let tab = app.tabBars.buttons[title]
        let button = tab.exists ? tab : app.buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    @MainActor
    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
