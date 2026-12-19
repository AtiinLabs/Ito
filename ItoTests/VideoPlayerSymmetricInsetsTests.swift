import XCTest
@testable import Ito

final class VideoPlayerSymmetricInsetsTests: XCTestCase {
    func testACameraOnOneSidePadsTheOtherSideToMatch() {
        // Landscape on the iPhone Duo's outer display: the camera side is inset, the other side is not.
        let leftCamera = VideoPlayerSymmetricInsets.padding(leading: 59, trailing: 0)
        XCTAssertEqual(leftCamera.leading, 0)
        XCTAssertEqual(leftCamera.trailing, 59)

        let rightCamera = VideoPlayerSymmetricInsets.padding(leading: 0, trailing: 47)
        XCTAssertEqual(rightCamera.leading, 47)
        XCTAssertEqual(rightCamera.trailing, 0)
    }

    func testEqualOrNoInsetsAddNothing() {
        let portrait = VideoPlayerSymmetricInsets.padding(leading: 0, trailing: 0)
        XCTAssertEqual(portrait.leading, 0)
        XCTAssertEqual(portrait.trailing, 0)

        let notchedLandscape = VideoPlayerSymmetricInsets.padding(leading: 59, trailing: 59)
        XCTAssertEqual(notchedLandscape.leading, 0)
        XCTAssertEqual(notchedLandscape.trailing, 0)
    }

    func testUnevenInsetsMeetAtTheWiderOne() {
        let uneven = VideoPlayerSymmetricInsets.padding(leading: 20, trailing: 50)
        XCTAssertEqual(uneven.leading + 20, uneven.trailing + 50)
        XCTAssertEqual(uneven.leading, 30)
    }
}
