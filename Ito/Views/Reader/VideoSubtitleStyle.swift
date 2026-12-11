import MediaAccessibility
import SwiftUI
import UIKit

/// Resolved subtitle typography and colors linked to the system Subtitles & Captioning settings and Dynamic Type.
nonisolated struct VideoSubtitleStyle: Equatable {
    struct EdgeShadow: Equatable {
        let color: Color
        let radius: CGFloat
        let x: CGFloat
        let y: CGFloat
    }

    let font: UIFont
    let foregroundColor: Color
    let backgroundColor: Color
    let windowColor: Color
    let windowCornerRadius: CGFloat
    let textEdgeStyle: MACaptionAppearanceTextEdgeStyle

    var edgeShadow: EdgeShadow? {
        switch textEdgeStyle {
        case .dropShadow:
            return EdgeShadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1.5)
        case .raised:
            return EdgeShadow(color: .black.opacity(0.85), radius: 1, x: 0, y: 1)
        case .depressed:
            return EdgeShadow(color: .black.opacity(0.85), radius: 1, x: 0, y: -1)
        case .uniform:
            return EdgeShadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 0)
        case .none, .undefined:
            return nil
        @unknown default:
            return nil
        }
    }

    static var defaultBaseFontSize: CGFloat {
        UIFontMetrics(forTextStyle: .title2).scaledValue(for: 22)
    }

    static func current(baseFontSize: CGFloat = defaultBaseFontSize) -> VideoSubtitleStyle {
        var fontBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let fontDescriptor = MACaptionAppearanceCopyFontDescriptorForStyle(.user, &fontBehavior, .default)

        var sizeBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let relativeSize = MACaptionAppearanceGetRelativeCharacterSize(.user, &sizeBehavior)

        var fgBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let fgColor = MACaptionAppearanceCopyForegroundColor(.user, &fgBehavior)
        var fgOpacityBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let fgOpacity = MACaptionAppearanceGetForegroundOpacity(.user, &fgOpacityBehavior)

        var bgBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let bgColor = MACaptionAppearanceCopyBackgroundColor(.user, &bgBehavior)
        var bgOpacityBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let bgOpacity = MACaptionAppearanceGetBackgroundOpacity(.user, &bgOpacityBehavior)

        var winBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let winColor = MACaptionAppearanceCopyWindowColor(.user, &winBehavior)
        var winOpacityBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let winOpacity = MACaptionAppearanceGetWindowOpacity(.user, &winOpacityBehavior)
        var winRadiusBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let winRadius = MACaptionAppearanceGetWindowRoundedCornerRadius(.user, &winRadiusBehavior)

        var edgeBehavior: MACaptionAppearanceBehavior = .useContentIfAvailable
        let edgeStyle = MACaptionAppearanceGetTextEdgeStyle(.user, &edgeBehavior)

        return resolve(
            baseFontSize: baseFontSize,
            fontDescriptor: fontDescriptor.takeRetainedValue() as UIFontDescriptor,
            relativeCharacterSize: relativeSize,
            foregroundCGColor: fgColor.takeRetainedValue(),
            foregroundOpacity: fgOpacity,
            backgroundCGColor: bgColor.takeRetainedValue(),
            backgroundOpacity: bgOpacity,
            windowCGColor: winColor.takeRetainedValue(),
            windowOpacity: winOpacity,
            windowCornerRadius: winRadius,
            textEdgeStyle: edgeStyle
        )
    }

    static func resolve(
        baseFontSize: CGFloat,
        fontDescriptor: UIFontDescriptor?,
        relativeCharacterSize: CGFloat,
        foregroundCGColor: CGColor?,
        foregroundOpacity: CGFloat,
        backgroundCGColor: CGColor?,
        backgroundOpacity: CGFloat,
        windowCGColor: CGColor?,
        windowOpacity: CGFloat,
        windowCornerRadius: CGFloat,
        textEdgeStyle: MACaptionAppearanceTextEdgeStyle
    ) -> VideoSubtitleStyle {
        let clampedScale: CGFloat
        if relativeCharacterSize.isFinite && relativeCharacterSize > 0 {
            clampedScale = min(max(relativeCharacterSize, 0.5), 2.5)
        } else {
            clampedScale = 1.0
        }

        let safeBaseSize = baseFontSize.isFinite && baseFontSize > 0 ? baseFontSize : 22
        let resolvedFontSize = (safeBaseSize * clampedScale).rounded(.toNearestOrAwayFromZero)

        let font: UIFont
        if let fontDescriptor {
            font = UIFont(descriptor: fontDescriptor, size: resolvedFontSize)
        } else {
            font = .boldSystemFont(ofSize: resolvedFontSize)
        }

        let fgColor = resolveColor(
            cgColor: foregroundCGColor,
            opacity: foregroundOpacity,
            fallback: .white,
            fallbackAlpha: 1.0
        )
        let bgColor = resolveColor(
            cgColor: backgroundCGColor,
            opacity: backgroundOpacity,
            fallback: .black,
            fallbackAlpha: 0.75
        )
        let resolvedWinOpacity = windowOpacity.isFinite && windowOpacity >= 0 ? min(windowOpacity, 1.0) : 0
        let winColor: Color
        if resolvedWinOpacity > 0 {
            winColor = resolveColor(
                cgColor: windowCGColor,
                opacity: resolvedWinOpacity,
                fallback: .clear,
                fallbackAlpha: resolvedWinOpacity
            )
        } else {
            winColor = .clear
        }

        let cornerRadius = windowCornerRadius.isFinite && windowCornerRadius > 0 ? windowCornerRadius : 8

        return VideoSubtitleStyle(
            font: font,
            foregroundColor: fgColor,
            backgroundColor: bgColor,
            windowColor: winColor,
            windowCornerRadius: cornerRadius,
            textEdgeStyle: textEdgeStyle
        )
    }

    private static func resolveColor(
        cgColor: CGColor?,
        opacity: CGFloat,
        fallback: UIColor,
        fallbackAlpha: CGFloat
    ) -> Color {
        let alpha = opacity.isFinite && opacity >= 0 ? min(opacity, 1.0) : fallbackAlpha
        if let cgColor {
            return Color(uiColor: UIColor(cgColor: cgColor).withAlphaComponent(alpha))
        }
        return Color(uiColor: fallback.withAlphaComponent(alpha))
    }
}
