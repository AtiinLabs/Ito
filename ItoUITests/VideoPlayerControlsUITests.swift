import XCTest

@MainActor
final class VideoPlayerControlsUITests: XCTestCase {
    // Generated locally: a 13-second, silent, 160×90 H.264 Baseline MP4 (one frame/second).
    // Passed through the launch environment; never shipped as an application asset.
    private static let videoFixtureBase64 = [
        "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",
        "z/VRf+qi/9VF/6qL/1UX8A=="
    ].joined()

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testVideoControlsTogglePauseAndAutoHideDuringPlayback() {
        let app = openFixture()
        let timeline = app.sliders["videoTimeline"]
        let playPause = app.buttons["videoPlayPause"]
        playPause.tap()
        XCTAssertTrue(app.buttons["videoClose"].isHittable)

        let controlsToggle = app.buttons["videoControlsToggle"]
        controlsToggle.tap()
        XCTAssertTrue(waitUntilGone(timeline, timeout: 5), "The controls did not hide")
        controlsToggle.tap()
        XCTAssertTrue(timeline.waitForExistence(timeout: 5), "The controls did not show")

        let hiddenWhilePaused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: timeline
        )
        hiddenWhilePaused.isInverted = true
        XCTAssertEqual(
            XCTWaiter.wait(for: [hiddenWhilePaused], timeout: 5),
            .completed,
            "Paused controls must remain visible beyond the playback auto-hide interval"
        )

        playPause.tap()
        XCTAssertTrue(waitUntilGone(timeline, timeout: 8), "Controls did not auto-hide during playback")
    }

    func testSkipIntroAndOutroSeekThroughRealPlaybackTimeline() {
        let app = openFixture()
        app.buttons["videoPlayPause"].tap()
        let timeline = app.sliders["videoTimeline"]
        let skip = app.buttons["videoSkipSegment"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        XCTAssertEqual(skip.label, "Skip Intro")
        skip.tap()
        XCTAssertTrue(waitForPosition(timeline, atLeast: 4))
        XCTAssertTrue(waitUntilGone(skip, timeout: 5))

        timeline.adjust(toNormalizedSliderPosition: 0.85)
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        XCTAssertEqual(skip.label, "Skip Outro")
        skip.tap()
        XCTAssertTrue(waitForPosition(timeline, atLeast: 12))
        XCTAssertTrue(waitUntilGone(skip, timeout: 5))
    }

    private func openFixture() -> XCUIApplication {
        let previousOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = previousOrientation }
        let app = XCUIApplication.english(arguments: [
            "--ui-test-reset-storage",
            "--ui-test-video-player"
        ])
        app.launchEnvironment["ITO_UI_TEST_VIDEO_BASE64"] = Self.videoFixtureBase64
        app.launch()
        let timeline = app.sliders["videoTimeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20), "The local H.264 player did not become ready")
        XCTAssertTrue(app.buttons["videoPlayPause"].waitForExistence(timeout: 5))
        return app
    }

    private func waitForPosition(_ timeline: XCUIElement, atLeast seconds: Int) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                guard let time = timeline.value as? String else { return false }
                let components = time.split(separator: ":").compactMap { Int($0) }
                guard components.count == 2 else { return false }
                return components[0] * 60 + components[1] >= seconds
            },
            object: timeline
        )
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
