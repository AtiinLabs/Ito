import SwiftUI

/// Starting looks offered in the subtitle appearance editor.
nonisolated enum VideoSubtitlePreset: CaseIterable, Identifiable, Sendable {
    case standard
    case classicYellow
    case outline
    case boxed
    case large

    var id: Self { self }

    var title: String {
        switch self {
        case .standard:
            return String(localized: "Default", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle appearance preset that restores the default look")
        case .classicYellow:
            return String(localized: "Classic Yellow", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle appearance preset with yellow text and an outline")
        case .outline:
            return String(localized: "Outline", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle appearance preset with white text and a heavy outline")
        case .boxed:
            return String(localized: "Boxed", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle appearance preset with text on a dark rounded box")
        case .large:
            return String(localized: "Large", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle appearance preset with larger text")
        }
    }

    /// Appearance for this preset. Placement, edge distance, and the two styling flags come from `current`, so a
    /// preset never moves the subtitles or changes whether the subtitle file's styling is used.
    func appearance(keepingLayoutOf current: VideoSubtitleAppearance) -> VideoSubtitleAppearance {
        var look = lookAppearance
        look.placement = current.placement
        look.edgeDistance = current.edgeDistance
        look.staysAboveControls = current.staysAboveControls
        look.usesSubtitleStyling = current.usesSubtitleStyling
        return look
    }

    private var lookAppearance: VideoSubtitleAppearance {
        var look = VideoSubtitleAppearance()
        switch self {
        case .standard:
            return look
        case .classicYellow:
            look.usesSystemDefaults = false
            look.fontWeight = .bold
            look.textColor = VideoSubtitleColor(red: 1, green: 1, blue: 0)
            look.textEdgeStyle = .outline
            look.backgroundOpacity = 0
        case .outline:
            look.usesSystemDefaults = false
            look.fontWeight = .bold
            look.textEdgeStyle = .outline
            look.outlineWidth = 3.5
            look.backgroundOpacity = 0
        case .boxed:
            look.usesSystemDefaults = false
            look.textEdgeStyle = .none
            look.backgroundOpacity = 0.75
            look.backgroundCornerRadius = 8
        case .large:
            look.usesSystemDefaults = false
            look.fontSize = 32
            look.backgroundOpacity = 0
        }
        return look
    }
}
