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
    let bottomPlacement: CGFloat

    func applying(_ appearance: VideoSubtitleAppearance) -> VideoSubtitleStyle {
        guard !appearance.usesSystemDefaults else { return self }

        let pointSize = UIFontMetrics(forTextStyle: .title2).scaledValue(for: appearance.fontSize)
        let baseFont: UIFont
        switch appearance.fontFamily {
        case .system:
            baseFont = .systemFont(ofSize: pointSize, weight: .semibold)
        case .serif, .rounded, .monospaced:
            let design: UIFontDescriptor.SystemDesign
            switch appearance.fontFamily {
            case .serif: design = .serif
            case .rounded: design = .rounded
            case .monospaced: design = .monospaced
            case .system: design = .default
            }
            let systemFont = UIFont.systemFont(ofSize: pointSize, weight: .semibold)
            let descriptor = systemFont.fontDescriptor.withDesign(design) ?? systemFont.fontDescriptor
            baseFont = UIFont(descriptor: descriptor, size: pointSize)
        }

        return VideoSubtitleStyle(
            font: baseFont,
            foregroundColor: appearance.textColor.color.opacity(appearance.textOpacity),
            backgroundColor: appearance.backgroundColor.color.opacity(appearance.backgroundOpacity),
            windowColor: appearance.windowColor.color.opacity(appearance.windowOpacity),
            windowCornerRadius: windowCornerRadius,
            textEdgeStyle: appearance.textEdgeStyle.captionStyle,
            bottomPlacement: CGFloat(appearance.bottomPlacement)
        )
    }

    static let defaultBottomPlacement: CGFloat = 28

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
            textEdgeStyle: textEdgeStyle,
            bottomPlacement: defaultBottomPlacement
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

/// User-selected subtitle appearance; system preferences remain active until customized.
nonisolated struct VideoSubtitleAppearance: Codable, Equatable, Sendable {
    var usesSystemDefaults = true
    var fontFamily: VideoSubtitleFontFamily = .system
    var fontSize = 22.0
    var textColor = VideoSubtitleColor(red: 1, green: 1, blue: 1)
    var textOpacity = 1.0
    var backgroundColor = VideoSubtitleColor(red: 0, green: 0, blue: 0)
    var backgroundOpacity = 0.75
    var windowColor = VideoSubtitleColor(red: 0, green: 0, blue: 0)
    var windowOpacity = 0.0
    var textEdgeStyle = VideoSubtitleTextEdge.dropShadow
    var bottomPlacement = 28.0

    static let systemDefault = VideoSubtitleAppearance()

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self),
              let value = String(bytes: data, encoding: .utf8) else {
            return "{}"
        }
        return value
    }

    init(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
              let appearance = try? JSONDecoder().decode(Self.self, from: data) else {
            self = .systemDefault
            return
        }
        self = appearance
        fontSize = min(max(fontSize, 12), 48)
        bottomPlacement = min(max(bottomPlacement, 16), 160)
        textOpacity = min(max(textOpacity, 0), 1)
        backgroundOpacity = min(max(backgroundOpacity, 0), 1)
        windowOpacity = min(max(windowOpacity, 0), 1)
        textColor.clamp()
        backgroundColor.clamp()
        windowColor.clamp()
    }

    init() {}
}

nonisolated enum VideoSubtitleFontFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case serif
    case rounded
    case monospaced

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .serif: "Serif"
        case .rounded: "Rounded"
        case .monospaced: "Monospaced"
        }
    }
}

nonisolated struct VideoSubtitleColor: Codable, Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue)
    }

    mutating func clamp() {
        red = min(max(red, 0), 1)
        green = min(max(green, 0), 1)
        blue = min(max(blue, 0), 1)
    }
}

nonisolated enum VideoSubtitleTextEdge: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case dropShadow
    case raised
    case depressed
    case uniform

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .none: "None"
        case .dropShadow: "Drop Shadow"
        case .raised: "Raised"
        case .depressed: "Depressed"
        case .uniform: "Uniform"
        }
    }

    var captionStyle: MACaptionAppearanceTextEdgeStyle {
        switch self {
        case .none: .none
        case .dropShadow: .dropShadow
        case .raised: .raised
        case .depressed: .depressed
        case .uniform: .uniform
        }
    }
}
