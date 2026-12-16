import CoreGraphics
import CoreText
import CoreVideo
import UIKit
import SwiftUI

/// Snapshot of the subtitle appearance used when cues are burned into PiP frames.
/// Colors are resolved on the main actor at construction so rendering never touches SwiftUI.
nonisolated struct VideoSubtitleBurnInStyle: Equatable, @unchecked Sendable {
    let source: VideoSubtitleStyle
    let font: UIFont
    let foreground: CGColor
    let background: CGColor
    let window: CGColor
    let cornerRadius: CGFloat
    let shadowColor: CGColor?
    let shadowRadius: CGFloat
    let shadowOffset: CGSize
    let bottomPlacement: CGFloat

    init(_ style: VideoSubtitleStyle) {
        source = style
        font = style.font
        foreground = UIColor(style.foregroundColor).cgColor
        background = UIColor(style.backgroundColor).cgColor
        window = UIColor(style.windowColor).cgColor
        cornerRadius = style.windowCornerRadius
        let shadow = style.edgeShadow
        shadowColor = shadow.map { UIColor($0.color).cgColor }
        shadowRadius = shadow?.radius ?? 0
        shadowOffset = CGSize(width: shadow?.x ?? 0, height: -(shadow?.y ?? 0))
        bottomPlacement = style.bottomPlacement
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
    }
}

nonisolated enum VideoSubtitleBurnInLayout {
    /// Point size used in PiP, clamped so text stays legible at small window sizes.
    static func pipPointSize(for style: VideoSubtitleBurnInStyle) -> CGFloat {
        min(max(style.font.pointSize * 0.6, 11), 18)
    }

    /// Font size in video pixels: the PiP point size scaled to the video's own resolution.
    static func pixelFontSize(
        style: VideoSubtitleBurnInStyle,
        screenScale: CGFloat,
        videoHeight: CGFloat,
        renderHeight: CGFloat
    ) -> CGFloat {
        let raw = pipPointSize(for: style) * screenScale * videoHeight / max(renderHeight, 1)
        return min(raw, 0.12 * videoHeight)
    }

    static func bottomMargin(style: VideoSubtitleBurnInStyle, videoHeight: CGFloat, renderHeight: CGFloat) -> CGFloat {
        style.bottomPlacement * 0.5 * videoHeight / max(renderHeight, 1)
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
}

nonisolated enum VideoSubtitleCueRasterizer {
    /// Renders one cue as a rounded caption box with its text. `pixelFontSize` is the target font size in video pixels.
    static func image(
        text: String,
        style: VideoSubtitleBurnInStyle,
        pixelFontSize: CGFloat,
        maxWidth: CGFloat
    ) -> CGImage? {
        let k = pixelFontSize / max(style.font.pointSize, 1)
        let padX = 16 * k
        let padY = 8 * k
        let font = UIFont(descriptor: style.font.fontDescriptor, size: pixelFontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: UIColor(cgColor: style.foreground),
            .paragraphStyle: paragraph
        ])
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
        context.setFillColor(style.window)
        context.addPath(CGPath(roundedRect: outer, cornerWidth: style.cornerRadius * k, cornerHeight: style.cornerRadius * k, transform: nil))
        context.fillPath()

        let inset = 4 * k
        let inner = outer.insetBy(dx: inset, dy: inset)
        context.setFillColor(style.background)
        context.addPath(CGPath(roundedRect: inner, cornerWidth: max(style.cornerRadius - inset, 0) * k, cornerHeight: max(style.cornerRadius - inset, 0) * k, transform: nil))
        context.fillPath()

        if let shadowColor = style.shadowColor {
            context.setShadow(
                offset: CGSize(width: style.shadowOffset.width * k, height: style.shadowOffset.height * k),
                blur: style.shadowRadius * k,
                color: shadowColor
            )
        }
        let textRect = CGRect(x: padX, y: padY, width: width - 2 * padX, height: height - 2 * padY)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), CGPath(rect: textRect, transform: nil), nil)
        CTFrameDraw(frame, context)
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
