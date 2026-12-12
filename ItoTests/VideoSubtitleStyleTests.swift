import MediaAccessibility
import SwiftUI
import UIKit
import XCTest
@testable import Ito

@MainActor
final class VideoSubtitleStyleTests: XCTestCase {
    func testCustomAppearanceSurvivesPersistenceAndAppliesVisibleSettings() {
        var appearance = VideoSubtitleAppearance()
        appearance.usesSystemDefaults = false
        appearance.fontFamily = .serif
        appearance.fontSize = 36
        appearance.textOpacity = 0.6
        appearance.backgroundOpacity = 0.3
        appearance.textEdgeStyle = .uniform
        appearance.bottomPlacement = 84
        let restored = VideoSubtitleAppearance(rawValue: appearance.rawValue)
        XCTAssertEqual(restored, appearance)
        let style = VideoSubtitleStyle.current().applying(restored)
        XCTAssertEqual(style.font.pointSize, UIFontMetrics(forTextStyle: .title2).scaledValue(for: 36))
        XCTAssertEqual(style.textEdgeStyle, .uniform)
        XCTAssertEqual(style.bottomPlacement, 84)
        XCTAssertEqual(style.foregroundColor, restored.textColor.color.opacity(0.6))
        XCTAssertEqual(style.backgroundColor, restored.backgroundColor.color.opacity(0.3))
    }

    func testCorruptAppearanceAndResetPreserveSystemCaptionPreferences() {
        let system = VideoSubtitleStyle.current()
        XCTAssertEqual(system.applying(VideoSubtitleAppearance(rawValue: "invalid")), system)
        XCTAssertEqual(system.applying(.systemDefault), system)
    }

    func testRestoredAppearanceBoundsKeepFontsAndColorsWithinEditorRanges() {
        var stored = VideoSubtitleAppearance()
        stored.usesSystemDefaults = false
        stored.fontSize = 1e200
        stored.bottomPlacement = -100
        stored.textColor = VideoSubtitleColor(red: 3, green: -2, blue: 0.5)
        stored.textOpacity = 100
        let restored = VideoSubtitleAppearance(rawValue: stored.rawValue)
        XCTAssertEqual(restored.fontSize, 48)
        XCTAssertEqual(restored.bottomPlacement, 16)
        XCTAssertEqual(restored.textOpacity, 1)
        XCTAssertEqual(restored.textColor, VideoSubtitleColor(red: 1, green: 0, blue: 0.5))
    }

    func testDefaultFallbackProducesReadableStyle() {
        let style = VideoSubtitleStyle.resolve(
            baseFontSize: 22,
            fontDescriptor: nil,
            relativeCharacterSize: 0,
            foregroundCGColor: nil,
            foregroundOpacity: -1,
            backgroundCGColor: nil,
            backgroundOpacity: -1,
            windowCGColor: nil,
            windowOpacity: 0,
            windowCornerRadius: 0,
            textEdgeStyle: .none
        )

        XCTAssertEqual(style.font.pointSize, 22)
        XCTAssertEqual(style.windowCornerRadius, 8)
        XCTAssertEqual(style.windowColor, .clear)
        XCTAssertNil(style.edgeShadow)
    }

    func testRelativeCharacterSizeClampsAndScalesFontSize() {
        let small = VideoSubtitleStyle.resolve(
            baseFontSize: 20,
            fontDescriptor: nil,
            relativeCharacterSize: 0.1,
            foregroundCGColor: nil,
            foregroundOpacity: 1,
            backgroundCGColor: nil,
            backgroundOpacity: 0.75,
            windowCGColor: nil,
            windowOpacity: 0,
            windowCornerRadius: 8,
            textEdgeStyle: .none
        )
        let large = VideoSubtitleStyle.resolve(
            baseFontSize: 20,
            fontDescriptor: nil,
            relativeCharacterSize: 4.0,
            foregroundCGColor: nil,
            foregroundOpacity: 1,
            backgroundCGColor: nil,
            backgroundOpacity: 0.75,
            windowCGColor: nil,
            windowOpacity: 0,
            windowCornerRadius: 8,
            textEdgeStyle: .none
        )

        XCTAssertEqual(small.font.pointSize, 10)
        XCTAssertEqual(large.font.pointSize, 50)
    }

    func testCustomFontDescriptorIsHonored() {
        let descriptor = UIFontDescriptor(name: "Courier", size: 12)
        let style = VideoSubtitleStyle.resolve(
            baseFontSize: 20,
            fontDescriptor: descriptor,
            relativeCharacterSize: 1.5,
            foregroundCGColor: UIColor.yellow.cgColor,
            foregroundOpacity: 0.9,
            backgroundCGColor: UIColor.blue.cgColor,
            backgroundOpacity: 0.5,
            windowCGColor: UIColor.green.cgColor,
            windowOpacity: 0.4,
            windowCornerRadius: 12,
            textEdgeStyle: .dropShadow
        )

        XCTAssertEqual(style.font.pointSize, 30)
        XCTAssertTrue(style.font.fontName.localizedCaseInsensitiveContains("Courier"))
        XCTAssertEqual(style.windowCornerRadius, 12)
        XCTAssertNotEqual(style.windowColor, .clear)
        XCTAssertNotNil(style.edgeShadow)
    }

    func testEdgeShadowMatchesEdgeStyle() {
        for edgeStyle in [
            MACaptionAppearanceTextEdgeStyle.dropShadow,
            .raised,
            .depressed,
            .uniform
        ] {
            let style = VideoSubtitleStyle.resolve(
                baseFontSize: 22,
                fontDescriptor: nil,
                relativeCharacterSize: 1,
                foregroundCGColor: nil,
                foregroundOpacity: 1,
                backgroundCGColor: nil,
                backgroundOpacity: 0.75,
                windowCGColor: nil,
                windowOpacity: 0,
                windowCornerRadius: 8,
                textEdgeStyle: edgeStyle
            )
            XCTAssertNotNil(style.edgeShadow, "Expected edge shadow for \(edgeStyle)")
        }

        let noneStyle = VideoSubtitleStyle.resolve(
            baseFontSize: 22,
            fontDescriptor: nil,
            relativeCharacterSize: 1,
            foregroundCGColor: nil,
            foregroundOpacity: 1,
            backgroundCGColor: nil,
            backgroundOpacity: 0.75,
            windowCGColor: nil,
            windowOpacity: 0,
            windowCornerRadius: 8,
            textEdgeStyle: .undefined
        )
        XCTAssertNil(noneStyle.edgeShadow)
    }

    func testCurrentReadsSystemCaptionSettingsWithoutCrashing() {
        let style = VideoSubtitleStyle.current(baseFontSize: 22)
        XCTAssertGreaterThan(style.font.pointSize, 0)
        XCTAssertGreaterThan(style.windowCornerRadius, 0)
    }
}
