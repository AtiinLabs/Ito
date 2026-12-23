import AVFoundation
import CoreGraphics
import CoreVideo
import XCTest
@testable import Ito

@MainActor
final class VideoSubtitleBurnInTests: XCTestCase {
    // MARK: Timeline mapping

    func testTimelineUsesSeekableRangeWhenPresent() {
        let state = transport(duration: 100, seekableRange: 5...50)

        let range = VideoPictureInPictureTimeline.timeRange(for: state)

        XCTAssertEqual(CMTimeGetSeconds(range.start), 5, accuracy: 0.001)
        XCTAssertEqual(CMTimeGetSeconds(range.end), 50, accuracy: 0.001)
    }

    func testTimelineFallsBackToDurationWhenSeekableRangeIsEmpty() {
        let state = transport(duration: 100, seekableRange: 7...7)

        let range = VideoPictureInPictureTimeline.timeRange(for: state)

        XCTAssertEqual(CMTimeGetSeconds(range.start), 0, accuracy: 0.001)
        XCTAssertEqual(CMTimeGetSeconds(range.end), 100, accuracy: 0.001)
    }

    func testTimelineIsUnboundedWhenNoDurationIsKnown() {
        let range = VideoPictureInPictureTimeline.timeRange(for: transport(duration: nil, seekableRange: nil))

        XCTAssertEqual(CMTimeGetSeconds(range.start), 0, accuracy: 0.001)
        XCTAssertTrue(range.duration.isPositiveInfinity)
    }

    func testTimelineTreatsZeroDurationAsUnknown() {
        let range = VideoPictureInPictureTimeline.timeRange(for: transport(duration: 0, seekableRange: nil))

        XCTAssertTrue(range.duration.isPositiveInfinity)
    }

    func testPausedStateFollowsWantsPlayback() {
        XCTAssertTrue(VideoPictureInPictureTimeline.isPaused(transport(wantsPlayback: false)))
        XCTAssertFalse(VideoPictureInPictureTimeline.isPaused(transport(wantsPlayback: true)))
    }

    // MARK: Cue lookup

    func testCueLookupIncludesStartAndExcludesEnd() {
        let cues = VTTParser.parse(Self.overlappingVTT)

        XCTAssertEqual(cues.activeCues(at: 1.0).map(\.text), ["Hello"])
        XCTAssertEqual(cues.activeCues(at: 3.0).map(\.text), ["Overlap"])
        XCTAssertTrue(cues.activeCues(at: 4.0).isEmpty)
    }

    func testCueLookupReturnsEveryOverlappingCueInFileOrder() {
        let cues = VTTParser.parse(Self.overlappingVTT)

        XCTAssertEqual(cues.activeCues(at: 2.7).map(\.text), ["Hello", "Overlap"])
    }

    func testCueLookupReturnsNoCuesOutsideEveryCue() {
        let cues = VTTParser.parse(Self.overlappingVTT)

        XCTAssertTrue(cues.activeCues(at: 0.5).isEmpty)
        XCTAssertTrue(cues.activeCues(at: 4.5).isEmpty)
    }

    // MARK: Layout

    func testSubtitlesKeepTheirFullScreenShareOfThePicture() {
        let style = customStyle(fontSize: 22)
        let fullScreenShare = style.source.pointSize / 390

        for height in [360.0, 720, 1080] {
            let size = CGSize(width: height * 16 / 9, height: height)
            let share = VideoSubtitleBurnInLayout.pixelFontSize(style: style, videoSize: size) / height
            XCTAssertEqual(share, fullScreenShare, accuracy: 0.01, "\(height)")
        }
    }

    func testVeryLargeTextIsCapped() {
        let style = customStyle(fontSize: 48)

        let pixels = VideoSubtitleBurnInLayout.pixelFontSize(style: style, videoSize: CGSize(width: 1280, height: 720))

        XCTAssertEqual(pixels, 72, accuracy: 0.001)
    }

    func testVerticalVideoIsSizedByItsWidth() {
        let style = customStyle(fontSize: 22)
        let wide = CGSize(width: 1920, height: 1080)
        let tall = CGSize(width: 1080, height: 1920)

        XCTAssertEqual(
            VideoSubtitleBurnInLayout.pixelFontSize(style: style, videoSize: tall),
            VideoSubtitleBurnInLayout.pixelFontSize(style: style, videoSize: wide)
        )
        XCTAssertEqual(
            VideoSubtitleBurnInLayout.edgeMargin(style: style, videoSize: tall),
            VideoSubtitleBurnInLayout.edgeMargin(style: style, videoSize: wide)
        )
    }

    func testCueRectIsCenteredHorizontallyAndAboveMargin() {
        let frame = CGSize(width: 640, height: 360)
        let image = CGSize(width: 200, height: 40)

        let rect = VideoSubtitleBurnInLayout.rect(imageSize: image, frameSize: frame, bottomMargin: 20)

        XCTAssertEqual(rect, CGRect(x: 220, y: 20, width: 200, height: 40))
        XCTAssertEqual(rect.midX, frame.width / 2, accuracy: 0.001)
        XCTAssertLessThanOrEqual(rect.maxY, frame.height)
    }

    // MARK: Compositor

    func testCompositeLeavesSourceFrameUnchangedAndDrawsOnlyInsideCueRect() throws {
        let width = 100
        let height = 60
        let source = try makeFilledBuffer(width: width, height: height, value: 0x40)
        let pool = try XCTUnwrap(VideoFrameCompositor.makePool(width: width, height: height, maxBuffers: 2))
        let cue = try makeSolidImage(width: 40, height: 20)
        let rect = CGRect(x: 10, y: 5, width: 40, height: 20)

        let output = try XCTUnwrap(VideoFrameCompositor.composite(source: source, pool: pool, cue: cue, rect: rect))

        let sourcePixels = pixels(of: source)
        let outputPixels = pixels(of: output)
        XCTAssertEqual(sourcePixels.count, outputPixels.count)
        var changedCount = 0
        for row in 0..<height {
            for column in 0..<width {
                let offset = row * width + column
                guard sourcePixels[offset] != outputPixels[offset] else { continue }
                changedCount += 1
                // Bitmap rows are top-down; the rect is bottom-left based.
                let y = CGFloat(height - 1 - row)
                XCTAssertTrue(rect.contains(CGPoint(x: CGFloat(column) + 0.5, y: y + 0.5)),
                              "changed pixel at (\(column), \(row)) lies outside the cue rect")
            }
        }
        XCTAssertGreaterThan(changedCount, 0)
    }

    func testCompositeReturnsNilWhenPoolIsExhaustedSoFrameCanPassThrough() throws {
        let source = try makeFilledBuffer(width: 32, height: 32, value: 0)
        let pool = try XCTUnwrap(VideoFrameCompositor.makePool(width: 32, height: 32, maxBuffers: 1))
        let cue = try makeSolidImage(width: 8, height: 8)
        let rect = CGRect(x: 0, y: 0, width: 8, height: 8)

        let first = VideoFrameCompositor.composite(source: source, pool: pool, cue: cue, rect: rect)
        let second = VideoFrameCompositor.composite(source: source, pool: pool, cue: cue, rect: rect)

        XCTAssertNotNil(first)
        XCTAssertNil(second)
    }

    // MARK: Helpers

    private static let overlappingVTT = """
    WEBVTT

    00:00:01.000 --> 00:00:03.000
    Hello

    00:00:02.500 --> 00:00:04.000
    Overlap

    """

    private func customStyle(fontSize: Double) -> VideoSubtitleBurnInStyle {
        var appearance = VideoSubtitleAppearance.systemDefault
        appearance.usesSystemDefaults = false
        appearance.fontSize = fontSize
        return VideoSubtitleBurnInStyle(VideoSubtitleStyle.current().applying(appearance))
    }

    private func transport(
        duration: Double? = 10,
        wantsPlayback: Bool = true,
        seekableRange: ClosedRange<Double>? = nil
    ) -> VideoTransportState {
        VideoTransportState(
            status: wantsPlayback ? .playing : .paused,
            wantsPlayback: wantsPlayback,
            position: 0,
            duration: duration,
            itemGeneration: 1,
            seekableRange: seekableRange
        )
    }

    private func makeFilledBuffer(width: Int, height: Int, value: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            &buffer
        )
        let created = try XCTUnwrap(buffer, "CVPixelBufferCreate failed with \(status)")
        CVPixelBufferLockBaseAddress(created, [])
        defer { CVPixelBufferUnlockBaseAddress(created, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(created)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(created)
        for row in 0..<height {
            for byte in 0..<(width * 4) {
                base[row * stride + byte] = value
            }
        }
        return created
    }

    /// Reads each pixel as one 32-bit word so comparisons are per pixel, not per byte.
    private func pixels(of buffer: CVPixelBuffer) -> [UInt32] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var result: [UInt32] = []
        result.reserveCapacity(width * height)
        for row in 0..<height {
            let line = base.advanced(by: row * stride).assumingMemoryBound(to: UInt32.self)
            for column in 0..<width {
                result.append(line[column])
            }
        }
        return result
    }

    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}
