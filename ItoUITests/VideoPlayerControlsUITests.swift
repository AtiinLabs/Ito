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

        // With a next episode, the outro offers Next Episode in Skip Outro's place. Closing it means staying for the
        // credits, so Skip Outro does not take its place.
        timeline.adjust(toNormalizedSliderPosition: 0.85)
        let dismissUpNext = app.buttons["videoUpNextDismiss"]
        XCTAssertTrue(dismissUpNext.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["videoUpNextPlay"].exists)
        XCTAssertFalse(skip.exists)
        dismissUpNext.tap()
        XCTAssertTrue(waitUntilGone(dismissUpNext, timeout: 5))
        XCTAssertFalse(skip.waitForExistence(timeout: 2), "Skip Outro must not appear under the finger after closing")
    }

    func testDoubleTapRightClampsNearEndWhilePausedWithoutHidingControls() {
        let app = openFixture()
        let timeline = app.sliders["videoTimeline"]
        let playPause = app.buttons["videoPlayPause"]
        let controlsToggle = app.buttons["videoControlsToggle"]
        _ = pauseAtInterior(app)

        XCTAssertEqual(playPause.label, "Play")
        XCTAssertEqual(controlsToggle.label, "Hide Playback Controls")

        controlsToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).doubleTap()

        XCTAssertTrue(waitForPosition(timeline, "0:13"))
        XCTAssertTrue(timeline.exists, "A double tap must not hide the transport")
        XCTAssertEqual(playPause.label, "Play", "A seek must not start playback")
        XCTAssertEqual(controlsToggle.label, "Hide Playback Controls", "A double tap must not toggle controls")
    }

    func testDoubleTapLeftClampsNearStartWhilePausedWithoutHidingControls() {
        let app = openFixture()
        let timeline = app.sliders["videoTimeline"]
        let playPause = app.buttons["videoPlayPause"]
        let controlsToggle = app.buttons["videoControlsToggle"]
        _ = pauseAtInterior(app)

        XCTAssertEqual(playPause.label, "Play")
        XCTAssertEqual(controlsToggle.label, "Hide Playback Controls")

        controlsToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).doubleTap()

        XCTAssertTrue(waitForPosition(timeline, "0:00"))
        XCTAssertTrue(timeline.exists, "A double tap must not hide the transport")
        XCTAssertEqual(playPause.label, "Play", "A seek must not start playback")
        XCTAssertEqual(controlsToggle.label, "Hide Playback Controls", "A double tap must not toggle controls")
    }

    func testLockedScreenIgnoresDoubleTapsUntilUnlockRestoresTransport() {
        let app = openFixture()
        let timeline = app.sliders["videoTimeline"]
        let playPause = app.buttons["videoPlayPause"]
        let baseline = pauseAtInterior(app)
        XCTAssertEqual(playPause.label, "Play")

        app.buttons["videoPlaybackSettings"].tap()
        revealSettingsRow(app.buttons["videoLock"], in: app).tap()
        let unlock = app.buttons["videoUnlock"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 5), "The locked screen must show its unlock control")
        XCTAssertFalse(timeline.exists, "The transport must be hidden while locked")

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).doubleTap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).doubleTap()
        unlock.tap()

        XCTAssertTrue(timeline.waitForExistence(timeout: 5), "Unlocking must restore the transport")
        XCTAssertEqual(playPause.label, "Play")
        XCTAssertTrue(waitForPosition(timeline, baseline), "Gestures must not seek while the screen is locked")

        app.buttons["videoControlsToggle"]
            .coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
            .doubleTap()

        XCTAssertTrue(waitForPosition(timeline, "0:13"), "The surface must respond to gestures after unlocking")
        XCTAssertEqual(playPause.label, "Play")
    }

    func testPinchAndSideSwipesUpdateVideoSettingsWithoutChangingTheOtherLevel() {
        let app = openFixture()
        app.buttons["videoPlayPause"].tap()
        let surface = app.buttons["videoControlsToggle"]
        if surface.label == "Hide Playback Controls" {
            surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        }
        XCTAssertTrue(waitUntilGone(app.buttons["videoPlayPause"], timeout: 5))
        surface.pinch(withScale: 2, velocity: 2)
        let start = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.35))
        let end = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.8))
        start.press(forDuration: 0.05, thenDragTo: end)
        let settingsButton = app.buttons["videoPlaybackSettings"]
        if !settingsButton.exists {
            surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        }
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.tap()
        let volume = app.sliders["videoVolume"]
        XCTAssertTrue(volume.waitForExistence(timeout: 5))
        let loweredVolume = percentage(volume)
        XCTAssertLessThan(loweredVolume, 0.9)
        XCTAssertGreaterThanOrEqual(loweredVolume, 0)
        XCTAssertGreaterThan(percentage(app.sliders["videoZoom"]), 1.5)
        XCTAssertTrue(app.sliders["videoBrightness"].exists)
        app.buttons["Done"].tap()
        let leftStart = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7))
        let leftEnd = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.3))
        leftStart.press(forDuration: 0.05, thenDragTo: leftEnd)
        if !settingsButton.exists {
            surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        }
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.tap()
        XCTAssertEqual(percentage(volume), loweredVolume, accuracy: 0.02)
        let rotate = app.buttons["videoRotate"]
        rotate.tap()
        let guidance = app.staticTexts["Rotate your device to change the video orientation. The current window may not allow rotation."]
        let requestedOrDenied = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in rotate.label == "Restore Orientation" || guidance.exists },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [requestedOrDenied], timeout: 5), .completed)
        if rotate.label == "Restore Orientation" {
            rotate.tap()
            let restoredOrDenied = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in rotate.label == "Rotate to Landscape" || guidance.exists },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [restoredOrDenied], timeout: 5), .completed)
        }
    }

    func testEpisodeSelectionAndCaptionSettingsRemainInsideThePlayer() {
        let app = openFixture()
        app.buttons["videoPlayPause"].tap()
        app.buttons["videoNextEpisode"].tap()
        pausePlayback(app)
        XCTAssertTrue(waitUntilGone(app.buttons["videoNextEpisode"], timeout: 5))
        let timeline = app.sliders["videoTimeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        app.buttons["videoEpisodes"].tap()
        XCTAssertTrue(app.navigationBars["Episodes"].waitForExistence(timeout: 5))
        let firstEpisode = app.buttons["videoEpisode-0"]
        XCTAssertTrue(firstEpisode.waitForExistence(timeout: 5))
        firstEpisode.tap()
        pausePlayback(app)
        XCTAssertTrue(app.buttons["videoNextEpisode"].waitForExistence(timeout: 5))
        app.buttons["videoPlaybackSettings"].tap()
        revealSettingsRow(app.buttons["Subtitle Appearance"], in: app).tap()
        let systemStyle = app.switches["Use System Style"]
        XCTAssertTrue(
            scrollUntilHittable(systemStyle, in: app, upward: true),
            "The Use System Style switch should be reachable by scrolling the Subtitle Appearance editor"
        )
        let nativeSwitch = systemStyle.switches.firstMatch
        let control = nativeSwitch.exists ? nativeSwitch : systemStyle
        XCTAssertEqual(control.value as? String, "1", "Use System Style should start enabled by default")
        control.tap()
        let switchedOff = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "0"),
            object: control
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [switchedOff], timeout: 5),
            .completed,
            "Tapping Use System Style should switch it off"
        )
        let fontSize = app.sliders["videoSubtitleFontSize"]
        XCTAssertTrue(
            scrollUntilHittable(fontSize, in: app, upward: false),
            "The Size slider should be reachable again after scrolling back up in the editor"
        )
        let previousSize = fontSize.value as? String
        fontSize.adjust(toNormalizedSliderPosition: 0.7)
        XCTAssertNotEqual(
            fontSize.value as? String,
            previousSize,
            "Adjusting the Size slider should change its value"
        )
    }

    func testPausedTimelineScrubCommitsAcknowledgedPosition() {
        let app = openFixture()
        _ = pauseAtInterior(app)
        let timeline = app.sliders["videoTimeline"]
        timeline.adjust(toNormalizedSliderPosition: 0.7)
        XCTAssertTrue(waitForPosition(timeline, in: 8...11), "Releasing a paused scrub must commit the selected time, not revert to the pre-scrub position")
        XCTAssertEqual(app.buttons["videoPlayPause"].label, "Play")
    }

    func testDoubleTapCenterTogglesFillVideoFromPlaybackSettings() {
        let app = openFixture()
        pausePlayback(app)
        let controlsToggle = app.buttons["videoControlsToggle"]
        let settings = app.buttons["videoPlaybackSettings"]
        let fillVideo = app.switches["Fill Video"]
        controlsToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).doubleTap()
        if !settings.exists {
            controlsToggle.tap()
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(fillVideo.waitForExistence(timeout: 5))
        let nativeSwitch = fillVideo.switches.firstMatch
        let control = nativeSwitch.exists ? nativeSwitch : fillVideo
        XCTAssertEqual(control.value as? String, "1", "A center double tap must turn Fill Video on")
        let zoom = app.sliders["videoZoom"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(percentage(zoom), 1.0, "Fill Video must zoom the surface above 100%")
        app.buttons["Done"].tap()
        XCTAssertTrue(waitUntilGone(fillVideo, timeout: 5), "The Playback Settings sheet did not close")

        controlsToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).doubleTap()
        if !settings.exists {
            controlsToggle.tap()
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(fillVideo.waitForExistence(timeout: 5))
        let restoredZoom = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                guard let value = zoom.value as? String else { return false }
                let digits = value.filter { $0.isNumber || $0 == "." }
                return Double(digits).map { $0 / 100 == 1.0 } ?? false
            },
            object: nil
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [restoredZoom], timeout: 5),
            .completed,
            "Fill Video off must restore the surface zoom to 100%"
        )
        let reopenedSwitch = fillVideo.switches.firstMatch
        let reopenedControl = reopenedSwitch.exists ? reopenedSwitch : fillVideo
        let switchedOff = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "0"),
            object: reopenedControl
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [switchedOff], timeout: 5),
            .completed,
            "A second center double tap must turn Fill Video off"
        )
    }

    func testEmptyEpisodeKeepsCloseAndEpisodeRecoveryAvailable() {
        verifyEpisodeRecovery(result: "empty", message: "No playable streams found.")
    }

    func testFailedEpisodeKeepsCloseAndEpisodeRecoveryAvailable() {
        verifyEpisodeRecovery(result: "error", message: "Error Loading Video")
    }

    private func verifyEpisodeRecovery(result: String, message: String) {
        let app = openFixture(secondEpisodeResult: result)
        pausePlayback(app)
        app.buttons["videoNextEpisode"].tap()
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["videoClose"].isHittable)
        app.buttons["videoEpisodes"].tap()
        let firstEpisode = app.buttons["videoEpisode-0"]
        XCTAssertTrue(firstEpisode.waitForExistence(timeout: 5))
        firstEpisode.tap()
        let timeline = app.sliders["videoTimeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        pausePlayback(app)
        XCTAssertTrue(app.buttons["videoNextEpisode"].isHittable)
    }

    private func pausePlayback(_ app: XCUIApplication) {
        let playback = app.buttons["videoPlayPause"]
        if !playback.exists {
            let surface = app.buttons["videoControlsToggle"]
            XCTAssertTrue(surface.exists || surface.waitForExistence(timeout: 5))
            if surface.label == "Show Playback Controls" {
                surface.tap()
            }
        }
        XCTAssertTrue(playback.exists || playback.waitForExistence(timeout: 5))
        if playback.label == "Pause" {
            playback.tap()
        }
        XCTAssertEqual(playback.label, "Play")
    }

    private func pauseAtInterior(_ app: XCUIApplication) -> String {
        let playPause = app.buttons["videoPlayPause"]
        playPause.tap()
        XCTAssertEqual(playPause.label, "Play")
        let skip = app.buttons["videoSkipSegment"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        XCTAssertEqual(skip.label, "Skip Intro")
        skip.tap()
        let timeline = app.sliders["videoTimeline"]
        XCTAssertTrue(waitForPosition(timeline, in: 4...9))
        return timeline.value as? String ?? ""
    }

    private func waitForPosition(_ timeline: XCUIElement, in range: ClosedRange<Int>) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                guard let time = timeline.value as? String else { return false }
                let parts = time.split(separator: ":").compactMap { Int($0) }
                guard parts.count == 2 else { return false }
                return range.contains(parts[0] * 60 + parts[1])
            },
            object: timeline
        )
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }

    private func percentage(_ element: XCUIElement) -> Double {
        let value = (element.value as? String ?? "").filter { $0.isNumber || $0 == "." }
        guard let number = Double(value) else {
            XCTFail("Expected a native percentage value")
            return .nan
        }
        return number / 100
    }

    private func waitForPosition(_ timeline: XCUIElement, _ expectedTime: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expectedTime),
            object: timeline
        )
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }

    private func openFixture(secondEpisodeResult: String? = nil) -> XCUIApplication {
        let previousOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = previousOrientation }
        let app = XCUIApplication.english(arguments: [
            "--ui-test-reset-storage",
            "--ui-test-video-player"
        ])
        app.launchEnvironment["ITO_UI_TEST_VIDEO_BASE64"] = Self.videoFixtureBase64
        app.launchEnvironment["ITO_UI_TEST_VIDEO_SECOND_EPISODE_RESULT"] = secondEpisodeResult
        app.launch()
        let surface = app.buttons["videoControlsToggle"]
        XCTAssertTrue(surface.exists || surface.waitForExistence(timeout: 20), "The local H.264 player did not become ready")
        if surface.label == "Show Playback Controls" {
            surface.tap()
        }
        let timeline = app.sliders["videoTimeline"]
        XCTAssertTrue(timeline.exists || timeline.waitForExistence(timeout: 5))
        let playback = app.buttons["videoPlayPause"]
        XCTAssertTrue(playback.exists || playback.waitForExistence(timeout: 5))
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

    /// The Playback Settings form only creates rows on screen; in landscape on a phone, lower rows need a scroll.
    private func revealSettingsRow(_ row: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        for _ in 0..<4 where !row.isHittable {
            form.swipeUp()
        }
        return row
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Swipes the app until `element` exists and is hittable, at most `maxSwipes` times.
    private func scrollUntilHittable(
        _ element: XCUIElement,
        in app: XCUIApplication,
        upward: Bool,
        maxSwipes: Int = 12
    ) -> Bool {
        // Swipe the scrolling form when there is one: in a short landscape sheet a swipe across the whole app can
        // land outside it.
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return true }
            let form = app.collectionViews.firstMatch
            let scroller: XCUIElement = form.exists ? form : app
            if upward {
                scroller.swipeUp()
            } else {
                scroller.swipeDown()
            }
        }
        return element.exists && element.isHittable
    }

    func testAutomaticSubtitlePickShowsBannerThatUndoDismisses() {
        let app = openFinderFixture("auto")
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 10), "The automatic pick banner did not appear")
        undo.tap()
        XCTAssertTrue(waitForDisappearance(of: undo), "Undo did not dismiss the banner")
    }

    func testTheAutomaticPickBannerHidesItself() {
        let app = openFinderFixture("auto")
        let banner = app.descendants(matching: .any)["videoSubtitleBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "The automatic pick banner did not appear")
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 15), .completed, "The banner did not hide itself")
    }

    func testSwipingTheAutomaticPickBannerUpDismissesIt() {
        let app = openFinderFixture("auto")
        let banner = app.descendants(matching: .any)["videoSubtitleBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "The automatic pick banner did not appear")
        let start = banner.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)))
        XCTAssertTrue(waitForDisappearance(of: banner), "Swiping up did not dismiss the banner")
    }

    func testFindSubtitlesButtonSearchesAndAppliesAPickedResult() {
        let app = openFinderFixture("manual")
        let find = app.buttons["videoFindSubtitles"]
        XCTAssertTrue(find.waitForExistence(timeout: 5), "Find Subtitles is missing from the top bar")
        find.tap()
        let result = app.buttons.matching(NSPredicate(format: "label CONTAINS 'en.srt'")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10), "The search sheet showed no results")
        result.tap()
        XCTAssertTrue(waitForDisappearance(of: result), "The sheet did not close after the subtitle was applied")
    }

    func testUpNextCardAppearsDuringTheOutroAndPlaysTheNextEpisode() {
        let app = openFixture()
        let card = app.descendants(matching: .any)["videoUpNext"]
        XCTAssertTrue(card.waitForExistence(timeout: 20), "The Up Next card did not appear during the outro")
        let play = app.buttons["videoUpNextPlay"]
        XCTAssertTrue(play.exists)
        XCTAssertTrue(app.buttons["videoUpNextDismiss"].exists)
        XCTAssertFalse(app.buttons["videoSkipSegment"].exists, "Skip Outro should give way to the Up Next card")
        play.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: card)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "The card stayed after starting the next episode")
    }

    func testSwipingTheUpNextButtonAwayDismissesWithoutPlaying() {
        let app = openFixture()
        app.buttons["videoPlayPause"].tap()
        app.sliders["videoTimeline"].adjust(toNormalizedSliderPosition: 0.85)
        let play = app.buttons["videoUpNextPlay"]
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        let start = play.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 160, dy: 0)))
        XCTAssertTrue(waitUntilGone(play, timeout: 5), "A right swipe should hide the Next Episode button")
        // Starting the next episode would show its Skip Intro; a dismissal shows no skip button at all.
        XCTAssertFalse(app.buttons["videoSkipSegment"].waitForExistence(timeout: 2), "The swipe must dismiss, not start the next episode")
    }

    private func openFinderFixture(_ mode: String) -> XCUIApplication {
        let app = XCUIApplication.english(arguments: ["--ui-test-reset-storage", "--ui-test-video-player"])
        app.launchEnvironment["ITO_UI_TEST_VIDEO_BASE64"] = Self.videoFixtureBase64
        app.launchEnvironment["ITO_UI_TEST_VIDEO_SUBTITLE_FINDER"] = mode
        app.launch()
        let surface = app.buttons["videoControlsToggle"]
        XCTAssertTrue(surface.waitForExistence(timeout: 20), "The local H.264 player did not become ready")
        if surface.label == "Show Playback Controls" {
            surface.tap()
        }
        return app
    }

    private func waitForDisappearance(of element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 10) == .completed
    }
}
