import SwiftUI
import UIKit
import XCTest
@testable import Ito

@MainActor
final class VideoSubtitleStyleTests: XCTestCase {
    private func customStyle(_ configure: (inout VideoSubtitleAppearance) -> Void) -> VideoSubtitleStyle {
        var appearance = VideoSubtitleAppearance()
        appearance.usesSystemDefaults = false
        configure(&appearance)
        return VideoSubtitleStyle.current().applying(appearance)
    }

    func testCustomAppearanceSurvivesPersistenceAndAppliesVisibleSettings() {
        var appearance = VideoSubtitleAppearance()
        appearance.usesSystemDefaults = false
        appearance.fontFamily = .serif
        appearance.fontSize = 36
        appearance.textOpacity = 0.6
        appearance.backgroundOpacity = 0.3
        appearance.textEdgeStyle = .uniform
        appearance.edgeDistance = 84
        let restored = VideoSubtitleAppearance(rawValue: appearance.rawValue)
        XCTAssertEqual(restored, appearance)

        let style = VideoSubtitleStyle.current().applying(restored)
        XCTAssertEqual(style.pointSize, UIFontMetrics(forTextStyle: .title2).scaledValue(for: 36))
        XCTAssertEqual(style.textEdgeStyle, .uniform)
        XCTAssertEqual(style.edgeDistance, 84)
        XCTAssertEqual(style.typeface, .family(.serif, restored.fontWeight))
        XCTAssertEqual(style.uiTextColor, restored.textColor.uiColor(opacity: 0.6))
        XCTAssertEqual(style.uiWindowColor, restored.backgroundColor.uiColor(opacity: 0.3))
    }

    func testSystemDefaultAppearanceKeepsSystemCaptionPreferences() {
        let system = VideoSubtitleStyle.current()
        XCTAssertEqual(system.applying(.systemDefault), system)
    }

    func testCorruptAppearanceFallsBackToSystemDefault() {
        XCTAssertEqual(VideoSubtitleAppearance(rawValue: "invalid"), .systemDefault)
    }

    func testSavedAppearanceClampsNumbersToEditorRanges() {
        var stored = VideoSubtitleAppearance()
        stored.fontSize = 1e200
        stored.edgeDistance = -100
        stored.textColor = VideoSubtitleColor(red: 3, green: -2, blue: 0.5)
        stored.textOpacity = 100
        let restored = VideoSubtitleAppearance(rawValue: stored.rawValue)
        XCTAssertEqual(restored.fontSize, 48)
        XCTAssertEqual(restored.edgeDistance, 8)
        XCTAssertEqual(restored.textOpacity, 1)
        XCTAssertEqual(restored.textColor, VideoSubtitleColor(red: 1, green: 0, blue: 0.5))
    }

    func testSavedAppearanceWithLegacyBottomPlacementMigratesToEdgeDistance() {
        let legacy = #"{"bottomPlacement":84,"fontSize":30,"usesSystemDefaults":false}"#
        let restored = VideoSubtitleAppearance(rawValue: legacy)
        XCTAssertEqual(restored.edgeDistance, 84)
        XCTAssertEqual(restored.fontSize, 30)
        XCTAssertFalse(restored.usesSystemDefaults)
        XCTAssertEqual(restored.fontWeight, VideoSubtitleAppearance().fontWeight)
    }

    func testSavedAppearanceIgnoresUnknownFutureKeys() {
        let future = #"{"fontSize":30,"someFutureSetting":{"nested":true}}"#
        let restored = VideoSubtitleAppearance(rawValue: future)
        XCTAssertEqual(restored.fontSize, 30)
        XCTAssertEqual(restored.edgeDistance, VideoSubtitleAppearance().edgeDistance)
    }

    func testPresetsKeepLayoutOfCurrentAppearance() {
        var current = VideoSubtitleAppearance()
        current.placement = .top
        current.edgeDistance = 120
        current.staysAboveControls = false
        current.usesSubtitleStyling = false

        for preset in VideoSubtitlePreset.allCases {
            let applied = preset.appearance(keepingLayoutOf: current)
            XCTAssertEqual(applied.placement, .top, "\(preset)")
            XCTAssertEqual(applied.edgeDistance, 120, "\(preset)")
            XCTAssertFalse(applied.staysAboveControls, "\(preset)")
            XCTAssertFalse(applied.usesSubtitleStyling, "\(preset)")
        }
    }

    func testClassicYellowPresetUsesYellowOutlinedText() {
        let applied = VideoSubtitlePreset.classicYellow.appearance(keepingLayoutOf: VideoSubtitleAppearance())
        XCTAssertEqual(applied.textColor, VideoSubtitleColor(red: 1, green: 1, blue: 0))
        XCTAssertEqual(applied.textEdgeStyle, .outline)
    }

    func testBundledFontFamiliesResolveRegularAndBoldFaces() {
        for family in VideoSubtitleFontFamily.allCases {
            guard let stem = family.bundledFontStem else { continue }
            let postScriptStem = family == .merriweather ? "Merriweather36pt" : stem
            XCTAssertEqual(family.uiFont(pointSize: 20, weight: .regular).fontName, "\(postScriptStem)-Regular")
            XCTAssertEqual(family.uiFont(pointSize: 20, weight: .bold).fontName, "\(postScriptStem)-Bold")
        }
    }

    func testItalicRunGetsItalicTraitAndBoldRunGetsBoldTrait() {
        let style = customStyle { $0.fontFamily = .system }
        let italic = style.font(pointSize: 20, italic: true, bold: false)
        let bold = style.font(pointSize: 20, italic: false, bold: true)
        XCTAssertTrue(italic.fontDescriptor.symbolicTraits.contains(.traitItalic))
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.traitBold))
    }

    func testAttributedTextUsesItalicFontForItalicRun() {
        let style = customStyle { $0.fontFamily = .system }
        let runs = [VTTRun(text: "slant", isItalic: true, isBold: false, isUnderlined: false)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        let font = text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        XCTAssertTrue(font?.fontDescriptor.symbolicTraits.contains(.traitItalic) ?? false)
    }

    func testFillTextHasNoStrokeAttributes() {
        let style = customStyle { $0.textEdgeStyle = .outline }
        let runs = [VTTRun(text: "outlined", isItalic: false, isBold: false, isUnderlined: false)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        XCTAssertNil(text.attribute(.strokeWidth, at: 0, effectiveRange: nil))
        XCTAssertNil(text.attribute(.strokeColor, at: 0, effectiveRange: nil))
    }

    func testOutlinePassIsNilForNonOutlineStyles() {
        let runs = [VTTRun(text: "plain", isItalic: false, isBold: false, isUnderlined: false)]
        for edge in VideoSubtitleTextEdge.allCases where edge != .outline {
            let style = customStyle { $0.textEdgeStyle = edge }
            let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
            XCTAssertNil(VideoSubtitleAttributedText.outlinePass(of: text, style: style), "\(edge) should not produce an outline pass")
        }
    }

    func testOutlinePassStrokesWithEdgeColorAndPositiveProportionalWidth() {
        let style = customStyle { $0.textEdgeStyle = .outline }
        let runs = [VTTRun(text: "outlined", isItalic: false, isBold: false, isUnderlined: false)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        let outline = VideoSubtitleAttributedText.outlinePass(of: text, style: style)
        let width = outline?.attribute(.strokeWidth, at: 0, effectiveRange: nil) as? NSNumber
        let expectedWidth = Double(2 * style.outlineWidth / max(style.pointSize, 1) * 100)
        XCTAssertGreaterThan(width?.doubleValue ?? 0, 0)
        XCTAssertEqual(width?.doubleValue ?? 0, expectedWidth, accuracy: 0.0001)
        XCTAssertEqual(outline?.attribute(.strokeColor, at: 0, effectiveRange: nil) as? UIColor, style.uiEdgeColor)
        XCTAssertEqual(outline?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, style.uiEdgeColor)
    }

    func testOutlinePassLeavesFillTextColorInTheOriginalString() {
        let style = customStyle { $0.textEdgeStyle = .outline }
        let runs = [VTTRun(text: "outlined", isItalic: false, isBold: false, isUnderlined: false)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        let fill = text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        _ = VideoSubtitleAttributedText.outlinePass(of: text, style: style)
        XCTAssertEqual(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, fill)
        XCTAssertNotEqual(fill, style.uiEdgeColor)
    }

    func testReadableAuthorColorIsUsedWhenStylingIsOn() {
        let style = customStyle { $0.usesSubtitleStyling = true }
        let yellow = VTTColor(red: 1, green: 1, blue: 0, alpha: 1)
        let runs = [VTTRun(text: "hi", isItalic: false, isBold: false, isUnderlined: false, color: yellow)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        let color = text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        XCTAssertEqual(color, UIColor(red: 1, green: 1, blue: 0, alpha: 1))
    }

    func testUnreadableAuthorColorFallsBackToUserColor() {
        let style = customStyle { $0.usesSubtitleStyling = true }
        let black = VTTColor(red: 0, green: 0, blue: 0, alpha: 1)
        let runs = [VTTRun(text: "hi", isItalic: false, isBold: false, isUnderlined: false, color: black)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        let color = text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        XCTAssertEqual(color, style.uiTextColor)
    }

    func testAuthorColorIsIgnoredWhenStylingIsOff() {
        let style = customStyle { $0.usesSubtitleStyling = false }
        let yellow = VTTColor(red: 1, green: 1, blue: 0, alpha: 1)
        let runs = [VTTRun(text: "hi", isItalic: false, isBold: false, isUnderlined: false, color: yellow)]
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: 20)
        let color = text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        XCTAssertEqual(color, style.uiTextColor)
    }
}
