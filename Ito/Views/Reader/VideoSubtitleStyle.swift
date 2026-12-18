import MediaAccessibility
import SwiftUI
import UIKit

/// Screen edge a subtitle block is drawn against when its cue does not place itself.
nonisolated enum VideoSubtitlePlacement: String, Codable, CaseIterable, Identifiable, Sendable {
    case bottom
    case top

    var id: Self { self }
}

/// Weight of the chosen subtitle font. Bundled families ship Regular and Bold faces only.
nonisolated enum VideoSubtitleFontWeight: String, Codable, CaseIterable, Identifiable, Sendable {
    case regular
    case medium
    case bold

    var id: Self { self }

    var uiWeight: UIFont.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .bold: return .bold
        }
    }
}

/// Resolved subtitle typography, colors, and layout. Either linked to the system Subtitles & Captioning
/// settings or built from the user's ``VideoSubtitleAppearance``.
nonisolated struct VideoSubtitleStyle: Equatable {
    /// Where the glyphs come from: the system caption font, or a family and weight the user chose.
    enum Typeface: Equatable {
        case systemCaption(UIFontDescriptor)
        case family(VideoSubtitleFontFamily, VideoSubtitleFontWeight)
    }

    private(set) var pointSize: CGFloat
    private(set) var typeface: Typeface
    private(set) var uiTextColor: UIColor
    private(set) var uiBackgroundColor: UIColor
    private(set) var uiWindowColor: UIColor
    private(set) var uiEdgeColor: UIColor
    private(set) var outlineWidth: CGFloat
    private(set) var textEdgeStyle: VideoSubtitleTextEdge
    /// Corner radius of the box behind the subtitle text.
    private(set) var cornerRadius: CGFloat
    private(set) var placement: VideoSubtitlePlacement
    private(set) var edgeDistance: CGFloat
    private(set) var staysAboveControls: Bool
    private(set) var usesSubtitleStyling: Bool

    /// Font for one run of text. `italic` and `bold` add traits on top of the chosen typeface.
    func font(pointSize: CGFloat, italic: Bool, bold: Bool) -> UIFont {
        let base: UIFont
        switch typeface {
        case let .systemCaption(descriptor):
            base = UIFont(descriptor: descriptor, size: pointSize)
        case let .family(family, weight):
            base = family.uiFont(pointSize: pointSize, weight: bold ? .bold : weight)
        }
        guard italic || bold else { return base }
        var traits = base.fontDescriptor.symbolicTraits
        if italic { traits.insert(.traitItalic) }
        if bold { traits.insert(.traitBold) }
        guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: pointSize)
    }

    /// Style resolved from the system Subtitles & Captioning settings.
    static func current() -> VideoSubtitleStyle {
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

        let scale: CGFloat = relativeSize.isFinite && relativeSize > 0 ? min(max(relativeSize, 0.5), 2.5) : 1
        let basePointSize = UIFontMetrics(forTextStyle: .title2).scaledValue(for: 22)

        return VideoSubtitleStyle(
            pointSize: (basePointSize * scale).rounded(.toNearestOrAwayFromZero),
            typeface: .systemCaption(fontDescriptor.takeRetainedValue() as UIFontDescriptor),
            uiTextColor: systemColor(fgColor.takeRetainedValue(), opacity: fgOpacity, fallback: .white, fallbackAlpha: 1),
            uiBackgroundColor: systemColor(bgColor.takeRetainedValue(), opacity: bgOpacity, fallback: .black, fallbackAlpha: 0.75),
            uiWindowColor: systemColor(winColor.takeRetainedValue(), opacity: winOpacity, fallback: .clear, fallbackAlpha: 0),
            uiEdgeColor: .black,
            outlineWidth: 2.5,
            textEdgeStyle: VideoSubtitleTextEdge(systemStyle: edgeStyle),
            cornerRadius: winRadius.isFinite && winRadius > 0 ? winRadius : 8,
            placement: .bottom,
            edgeDistance: 28,
            staysAboveControls: true,
            usesSubtitleStyling: true
        )
    }

    /// Style for the user's appearance. Placement, edge distance, and the two styling flags always come from
    /// the appearance; font and colors come from the system only while "Use System Style" is on.
    func applying(_ appearance: VideoSubtitleAppearance) -> VideoSubtitleStyle {
        var style = appearance.usesSystemDefaults ? self : VideoSubtitleStyle.custom(appearance)
        style.placement = appearance.placement
        style.edgeDistance = CGFloat(appearance.edgeDistance)
        style.staysAboveControls = appearance.staysAboveControls
        style.usesSubtitleStyling = appearance.usesSubtitleStyling
        return style
    }

    private static func custom(_ appearance: VideoSubtitleAppearance) -> VideoSubtitleStyle {
        VideoSubtitleStyle(
            pointSize: UIFontMetrics(forTextStyle: .title2).scaledValue(for: CGFloat(appearance.fontSize)),
            typeface: .family(appearance.fontFamily, appearance.fontWeight),
            uiTextColor: appearance.textColor.uiColor(opacity: appearance.textOpacity),
            uiBackgroundColor: .clear,
            uiWindowColor: appearance.backgroundColor.uiColor(opacity: appearance.backgroundOpacity),
            uiEdgeColor: appearance.edgeColor.uiColor(opacity: 1),
            outlineWidth: CGFloat(appearance.outlineWidth),
            textEdgeStyle: appearance.textEdgeStyle,
            cornerRadius: CGFloat(appearance.backgroundCornerRadius),
            placement: .bottom,
            edgeDistance: CGFloat(appearance.edgeDistance),
            staysAboveControls: true,
            usesSubtitleStyling: true
        )
    }

    private static func systemColor(
        _ cgColor: CGColor?,
        opacity: CGFloat,
        fallback: UIColor,
        fallbackAlpha: CGFloat
    ) -> UIColor {
        let alpha = opacity.isFinite && opacity >= 0 ? min(opacity, 1) : fallbackAlpha
        let base = cgColor.map { UIColor(cgColor: $0) } ?? fallback
        return base.withAlphaComponent(alpha)
    }
}

/// User-selected subtitle appearance; system preferences remain active until customized.
nonisolated struct VideoSubtitleAppearance: Codable, Equatable, Sendable {
    static let systemDefault = VideoSubtitleAppearance()

    private enum LegacyCodingKeys: String, CodingKey {
        case bottomPlacement
    }

    var usesSystemDefaults = true
    var fontFamily: VideoSubtitleFontFamily = .system
    var fontWeight: VideoSubtitleFontWeight = .medium
    var fontSize = 22.0
    var textColor = VideoSubtitleColor(red: 1, green: 1, blue: 1)
    var textOpacity = 1.0
    var textEdgeStyle = VideoSubtitleTextEdge.dropShadow
    var edgeColor = VideoSubtitleColor(red: 0, green: 0, blue: 0)
    var outlineWidth = 2.5
    var backgroundColor = VideoSubtitleColor(red: 0, green: 0, blue: 0)
    var backgroundOpacity = 0.75
    var backgroundCornerRadius = 6.0
    var placement = VideoSubtitlePlacement.bottom
    var edgeDistance = 28.0
    var staysAboveControls = true
    var usesSubtitleStyling = true

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self),
              let value = String(bytes: data, encoding: .utf8) else {
            return "{}"
        }
        return value
    }

    /// Decodes tolerantly: a missing or malformed field takes its default, and every number is clamped to its
    /// range. Saves written before `edgeDistance` existed carry `bottomPlacement`, which is used in its place.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let defaults = VideoSubtitleAppearance()

        func decoded<Value: Decodable>(_ key: CodingKeys, _ fallback: Value) -> Value {
            (try? container.decodeIfPresent(Value.self, forKey: key)) ?? fallback
        }

        let legacyEdgeDistance = try? legacy.decodeIfPresent(Double.self, forKey: .bottomPlacement)

        usesSystemDefaults = decoded(.usesSystemDefaults, defaults.usesSystemDefaults)
        fontFamily = decoded(.fontFamily, defaults.fontFamily)
        fontWeight = decoded(.fontWeight, defaults.fontWeight)
        fontSize = Self.sanitized(decoded(.fontSize, defaults.fontSize), 12...48, fallback: defaults.fontSize)
        textColor = Self.clamped(decoded(.textColor, defaults.textColor))
        textOpacity = Self.sanitized(decoded(.textOpacity, defaults.textOpacity), 0...1, fallback: defaults.textOpacity)
        textEdgeStyle = decoded(.textEdgeStyle, defaults.textEdgeStyle)
        edgeColor = Self.clamped(decoded(.edgeColor, defaults.edgeColor))
        outlineWidth = Self.sanitized(decoded(.outlineWidth, defaults.outlineWidth), 1...6, fallback: defaults.outlineWidth)
        backgroundColor = Self.clamped(decoded(.backgroundColor, defaults.backgroundColor))
        backgroundOpacity = Self.sanitized(
            decoded(.backgroundOpacity, defaults.backgroundOpacity),
            0...1,
            fallback: defaults.backgroundOpacity
        )
        backgroundCornerRadius = Self.sanitized(
            decoded(.backgroundCornerRadius, defaults.backgroundCornerRadius),
            0...16,
            fallback: defaults.backgroundCornerRadius
        )
        placement = decoded(.placement, defaults.placement)
        edgeDistance = Self.sanitized(
            decoded(.edgeDistance, legacyEdgeDistance ?? defaults.edgeDistance),
            8...160,
            fallback: defaults.edgeDistance
        )
        staysAboveControls = decoded(.staysAboveControls, defaults.staysAboveControls)
        usesSubtitleStyling = decoded(.usesSubtitleStyling, defaults.usesSubtitleStyling)
    }

    init() {}

    init(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
              let appearance = try? JSONDecoder().decode(Self.self, from: data) else {
            self = .systemDefault
            return
        }
        self = appearance
    }

    private static func sanitized(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private static func clamped(_ color: VideoSubtitleColor) -> VideoSubtitleColor {
        var result = color
        result.clamp()
        return result
    }
}

/// Font family choices: system designs plus the faces shipped with Ito.
nonisolated enum VideoSubtitleFontFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case serif
    case rounded
    case monospaced
    case lora
    case karla
    case rubik
    case cardo
    case nunito
    case merriweather

    var id: Self { self }

    /// Family stem of a font shipped with Ito, or nil for the system designs.
    var bundledFontStem: String? {
        switch self {
        case .lora: return "Lora"
        case .karla: return "Karla"
        case .rubik: return "Rubik"
        case .cardo: return "Cardo"
        case .nunito: return "Nunito"
        case .merriweather: return "Merriweather"
        case .system, .serif, .rounded, .monospaced: return nil
        }
    }

    var isBundled: Bool { bundledFontStem != nil }

    /// Font at the given size and weight. Bundled families fall back to the system font if a face is missing.
    func uiFont(pointSize: CGFloat, weight: VideoSubtitleFontWeight) -> UIFont {
        if let stem = bundledFontStem {
            let isBold = weight == .bold
            // Merriweather's files carry the optical-size name in their PostScript names.
            let postScriptStem = self == .merriweather ? "Merriweather36pt" : stem
            let face = "\(postScriptStem)-\(isBold ? "Bold" : "Regular")"
            if let font = UIFont(name: face, size: pointSize) { return font }
            return .systemFont(ofSize: pointSize, weight: isBold ? .bold : .regular)
        }
        let base = UIFont.systemFont(ofSize: pointSize, weight: weight.uiWeight)
        let descriptor = base.fontDescriptor.withDesign(systemDesign) ?? base.fontDescriptor
        return UIFont(descriptor: descriptor, size: pointSize)
    }

    private var systemDesign: UIFontDescriptor.SystemDesign {
        switch self {
        case .serif: return .serif
        case .rounded: return .rounded
        case .monospaced: return .monospaced
        default: return .default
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

    func uiColor(opacity: Double) -> UIColor {
        UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(opacity))
    }
}

/// How glyph edges are drawn. The on-screen overlay and the burn-in share this mapping.
nonisolated enum VideoSubtitleTextEdge: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case dropShadow
    case raised
    case depressed
    case uniform
    case outline

    var id: Self { self }

    init(systemStyle: MACaptionAppearanceTextEdgeStyle) {
        switch systemStyle {
        case .dropShadow: self = .dropShadow
        case .raised: self = .raised
        case .depressed: self = .depressed
        case .uniform: self = .uniform
        case .none, .undefined: self = .none
        @unknown default: self = .none
        }
    }
}
