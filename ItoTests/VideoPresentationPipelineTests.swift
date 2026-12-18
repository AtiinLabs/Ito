import AVFoundation
import XCTest
@testable import Ito

@MainActor
final class VideoPresentationPipelineTests: XCTestCase {
    func testPipelineIsReleasedWhenOwnerDropsIt() {
        weak var weakPipeline: VideoPresentationPipeline?
        do {
            let pipeline = VideoPresentationPipeline(player: AVPlayer())
            weakPipeline = pipeline
            XCTAssertNotNil(weakPipeline)
        }

        XCTAssertNil(weakPipeline)
    }
}

final class VideoFrameGenerationTests: XCTestCase {
    func testTokenTakenBeforeAdvanceIsNotCurrentAfterAdvance() {
        let generation = VideoFrameGeneration()
        let staleToken = generation.advance()
        XCTAssertTrue(staleToken.isCurrent)

        generation.advance()

        XCTAssertFalse(staleToken.isCurrent)
    }

    func testTokenTakenAfterAdvanceIsCurrent() {
        let generation = VideoFrameGeneration()
        generation.advance()

        let token = generation.advance()

        XCTAssertTrue(token.isCurrent)
    }
}
