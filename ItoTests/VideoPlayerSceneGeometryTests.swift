import XCTest
import UIKit
@testable import Ito

@MainActor
final class VideoPlayerSceneGeometryTests: XCTestCase {
    func testDeniedRestoreRetainsOriginalOrientationForRetry() {
        let target = TestSceneTarget(orientation: .portrait)
        let geometry = VideoPlayerSceneGeometry()
        let outcomes = OutcomeRecorder()
        geometry.attach(to: target)

        geometry.enterFullscreen { outcomes.values.append($0) }
        geometry.exitFullscreen { outcomes.values.append($0) }

        XCTAssertEqual(target.requestedMasks, [.landscape, .portrait])
        assertLastRequested(outcomes.values)
        target.denialHandlers[1]()
        assertLastDenied(outcomes.values)

        geometry.exitFullscreen { outcomes.values.append($0) }

        XCTAssertEqual(target.requestedMasks, [.landscape, .portrait, .portrait])
        assertLastRequested(outcomes.values)
    }

    func testStaleEntryDenialCannotOverrideNewerRestore() {
        let target = TestSceneTarget(orientation: .portrait)
        let geometry = VideoPlayerSceneGeometry()
        let outcomes = OutcomeRecorder()
        geometry.attach(to: target)

        geometry.enterFullscreen { outcomes.values.append($0) }
        geometry.exitFullscreen { outcomes.values.append($0) }
        target.denialHandlers[0]()

        assertLastRequested(outcomes.values)
        XCTAssertEqual(outcomes.values.count, 2)

        target.denialHandlers[1]()
        assertLastDenied(outcomes.values)
        XCTAssertEqual(outcomes.values.count, 3)
    }

    func testDetachSuppressesLateDenialAndRestoresOriginalOrientation() {
        let target = TestSceneTarget(orientation: .portrait)
        let geometry = VideoPlayerSceneGeometry()
        let outcomes = OutcomeRecorder()
        geometry.attach(to: target)

        geometry.enterFullscreen { outcomes.values.append($0) }
        geometry.detach(from: target)
        target.denialHandlers[0]()

        assertLastRequested(outcomes.values)
        XCTAssertEqual(outcomes.values.count, 1)
        XCTAssertEqual(target.requestedMasks, [.landscape, .portrait])
    }

    private func assertLastRequested(
        _ outcomes: [VideoPlayerSceneGeometry.RequestOutcome],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let outcome = outcomes.last else {
            XCTFail("Expected a request outcome", file: file, line: line)
            return
        }
        if case .requested = outcome { return }
        XCTFail("Expected the latest outcome to be .requested", file: file, line: line)
    }

    private func assertLastDenied(
        _ outcomes: [VideoPlayerSceneGeometry.RequestOutcome],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let outcome = outcomes.last else {
            XCTFail("Expected a denial outcome", file: file, line: line)
            return
        }
        if case .denied = outcome { return }
        XCTFail("Expected the latest outcome to be .denied", file: file, line: line)
    }
}

@MainActor
private final class OutcomeRecorder {
    var values: [VideoPlayerSceneGeometry.RequestOutcome] = []
}

@MainActor
private final class TestSceneTarget: VideoPlayerSceneTarget {
    let interfaceOrientation: UIInterfaceOrientation
    private(set) var requestedMasks: [UIInterfaceOrientationMask] = []
    private(set) var denialHandlers: [@MainActor () -> Void] = []

    init(orientation: UIInterfaceOrientation) {
        interfaceOrientation = orientation
    }

    func requestVideoOrientation(
        _ mask: UIInterfaceOrientationMask,
        onDenied: @escaping @MainActor () -> Void
    ) {
        requestedMasks.append(mask)
        denialHandlers.append(onDenied)
    }
}
