import CoreGraphics
import CoreText
import CoreVideo
import UIKit
import SwiftUI

/// Snapshot of the subtitle appearance used when cues are burned into PiP frames.
/// Colors are resolved on the main actor at construction so rendering never touches SwiftUI.
nonisolated struct VideoSubtitleBurnInStyle: Equatable, @unchecked Sendable {
    let source: VideoSubtitleStyle

    init(_ style: VideoSubtitleStyle) {
        source = style
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
    }
}

nonisolated enum VideoSubtitleBurnInLayout {
    /// Short side, in points, of a phone screen showing the video full screen. Subtitles keep the share of the picture
    /// they have there, so they shrink and grow with the PiP window instead of covering a small one.
    static let referenceSide: CGFloat = 360
    /// Largest share of the picture's short side a line of text may take, for very large text settings.
    static let maximumFontShare: CGFloat = 0.1

    /// Font size in video pixels.
    static func pixelFontSize(style: VideoSubtitleBurnInStyle, videoSize: CGSize) -> CGFloat {
        min(style.source.pointSize / referenceSide, maximumFontShare) * min(videoSize.width, videoSize.height)
    }

    /// Half the full-screen distance: a PiP window has no controls or home indicator to clear.
    static func edgeMargin(style: VideoSubtitleBurnInStyle, videoSize: CGSize) -> CGFloat {
        style.source.edgeDistance * 0.5 / referenceSide * min(videoSize.width, videoSize.height)
    }

    /// Centered horizontally, bottom-anchored. Bitmap origin is bottom-left, as with CGContext.
    static func rect(imageSize: CGSize, frameSize: CGSize, bottomMargin: CGFloat) -> CGRect {
        CGRect(
            x: (frameSize.width - imageSize.width) / 2,
            y: bottomMargin,
            width: imageSize.width,
            height: imageSize.height
        )
    }

    /// Centered horizontally, top-anchored. Uses the same margin as `rect` so top and bottom cues share one inset.
    static func topRect(imageSize: CGSize, frameSize: CGSize, margin: CGFloat) -> CGRect {
        CGRect(
            x: (frameSize.width - imageSize.width) / 2,
            y: frameSize.height - margin - imageSize.height,
            width: imageSize.width,
            height: imageSize.height
        )
    }
}

nonisolated enum VideoSubtitleCueRasterizer {
    /// Renders one cue as a rounded caption box with its text. `pixelFontSize` is the target font size in video pixels.
    static func image(
        runs: [VTTRun],
        style: VideoSubtitleBurnInStyle,
        pixelFontSize: CGFloat,
        maxWidth: CGFloat
    ) -> CGImage? {
        let source = style.source
        let k = pixelFontSize / max(source.pointSize, 1)
        let padX = 16 * k
        let padY = 8 * k
        let attributed = NSMutableAttributedString(
            attributedString: VideoSubtitleAttributedText.make(runs: runs, style: source, pointSize: pixelFontSize)
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        attributed.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: attributed.length))
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let textWidthLimit = max(maxWidth - 2 * padX, 1)
        let fitted = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: textWidthLimit, height: .greatestFiniteMagnitude),
            nil
        )
        let width = ceil(min(fitted.width, textWidthLimit)) + 2 * padX
        let height = ceil(fitted.height) + 2 * padY
        guard width >= 1, height >= 1 else { return nil }
        guard let context = CGContext(
            data: nil,
            width: Int(width.rounded(.up)),
            height: Int(height.rounded(.up)),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let outer = CGRect(x: 0, y: 0, width: width, height: height)
        let cornerRadius = source.cornerRadius * k
        context.setFillColor(source.uiWindowColor.cgColor)
        context.addPath(CGPath(roundedRect: outer, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
        context.fillPath()

        let inset = 4 * k
        let inner = outer.insetBy(dx: inset, dy: inset)
        let innerRadius = max(source.cornerRadius - 4, 0) * k
        context.setFillColor(source.uiBackgroundColor.cgColor)
        context.addPath(CGPath(roundedRect: inner, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil))
        context.fillPath()

        let textRect = CGRect(x: padX, y: padY, width: width - 2 * padX, height: height - 2 * padY)
        let path = CGPath(rect: textRect, transform: nil)
        // The stroke-only pass goes first, so the outline grows outward under the glyph fill.
        if let outline = VideoSubtitleAttributedText.outlinePass(of: attributed, style: source) {
            let outlineSetter = CTFramesetterCreateWithAttributedString(outline as CFAttributedString)
            CTFrameDraw(CTFramesetterCreateFrame(outlineSetter, CFRange(location: 0, length: 0), path, nil), context)
        }
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil), context)
        return context.makeImage()
    }
}

/// BGRA buffers matching the source frame size, capped at `allocationThreshold` buffers in flight.
nonisolated struct VideoFramePool: @unchecked Sendable {
    let pool: CVPixelBufferPool
    let allocationThreshold: Int
}

nonisolated enum VideoFrameCompositor {
    static func makePool(width: Int, height: Int, maxBuffers: Int) -> VideoFramePool? {
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, pixelAttributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            return nil
        }
        return VideoFramePool(pool: pool, allocationThreshold: maxBuffers)
    }

    /// Copies `source` into a pooled buffer and draws `cue` at `rect`. Returns nil when the pool is exhausted or drawing fails,
    /// so the caller can pass the frame through without subtitles.
    static func composite(source: CVPixelBuffer, pool: VideoFramePool, cue: CGImage, rect: CGRect) -> CVPixelBuffer? {
        // The threshold is honoured only as an allocation-time auxiliary attribute; past it the pool refuses instead of growing.
        let auxAttributes = [kCVPixelBufferPoolAllocationThresholdKey: pool.allocationThreshold] as CFDictionary
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool.pool, auxAttributes, &destination) == kCVReturnSuccess,
              let target = destination else {
            return nil
        }
        CVBufferPropagateAttachments(source, target)
        let noFlags = CVPixelBufferLockFlags(rawValue: 0)
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(target, noFlags)
        defer {
            CVPixelBufferUnlockBaseAddress(target, noFlags)
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        let width = CVPixelBufferGetWidth(target)
        let height = CVPixelBufferGetHeight(target)
        guard CVPixelBufferGetWidth(source) == width, CVPixelBufferGetHeight(source) == height,
              let sourceBase = CVPixelBufferGetBaseAddress(source),
              let targetBase = CVPixelBufferGetBaseAddress(target)
        else { return nil }
        let sourceStride = CVPixelBufferGetBytesPerRow(source)
        let targetStride = CVPixelBufferGetBytesPerRow(target)
        let rowBytes = min(sourceStride, targetStride)
        for row in 0..<height {
            memcpy(targetBase + row * targetStride, sourceBase + row * sourceStride, rowBytes)
        }
        guard let context = CGContext(
            data: targetBase,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: targetStride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        context.draw(cue, in: rect)
        return target
    }
}

nonisolated enum VideoSubtitleDrawingRasterizer {
    /// Rasterizes every drawing onto a transparent frame-sized image, in video pixels with a top-left origin.
    /// Each drawing draws its shadow, then its outline, then its fill, so the outline sits under the fill.
    static func image(drawings: [SubtitleDrawing], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, !drawings.isEmpty else { return nil }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        // Drawing paths use a top-left origin, as the overlay does; flip the bitmap context to match.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setLineJoin(.round)
        for drawing in drawings {
            guard let path = drawing.path(in: frame) else { continue }
            if let shadow = drawing.shadow {
                let offset = drawing.shadowOffset(in: frame)
                context.saveGState()
                context.translateBy(x: offset, y: offset)
                context.addPath(path)
                context.setFillColor(shadow.cgColor)
                context.fillPath()
                context.restoreGState()
            }
            if let outline = drawing.outline {
                context.addPath(path)
                context.setStrokeColor(outline.cgColor)
                context.setLineWidth(2 * drawing.outlineWidth(in: frame))
                context.strokePath()
            }
            if let fill = drawing.fill {
                context.addPath(path)
                context.setFillColor(fill.cgColor)
                context.fillPath()
            }
        }
        return context.makeImage()
    }
}
