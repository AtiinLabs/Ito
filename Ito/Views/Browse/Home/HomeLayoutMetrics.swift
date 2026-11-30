import CoreGraphics
import Foundation
import SwiftUI

/// The spotlight's arrangement follows available width, not device orientation.
nonisolated enum HomeLayoutMode: Equatable {
    case narrow
    case wide

    static func make(width: CGFloat, isAccessibilitySize: Bool) -> HomeLayoutMode {
        width >= 600 && !isAccessibilitySize ? .wide : .narrow
    }
}

/// Shared dimensions for the source home only.
nonisolated enum HomeLayoutMetrics {
    static let coordinateSpaceName = "source-home"

    /// A partial next poster makes horizontal scrolling discoverable.
    static func posterWidth(forWidth width: CGFloat) -> CGFloat {
        min(max(((width - 40) / 3.2).rounded(.down), 100), 144)
    }

    static func sectionColumns(forWidth width: CGFloat, isAccessibilitySize: Bool) -> Int {
        width >= 900 && !isAccessibilitySize ? 2 : 1
    }

    /// Standard text sizes use these starting heights; accessibility layouts fit their content. A short viewport, such as
    /// a landscape phone, lowers the hero so the shelves below it stay reachable.
    static func heroHeight(forWidth width: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        min(width >= 600 ? 420 : 480, max(viewportHeight * 0.75, 280))
    }
}

/// Clips a view at its trailing edge only: the right in left-to-right layouts, the left in right-to-left ones. The
/// other edges reach a full view size beyond the frame, so content that scrolls under the navigation bar, the search
/// bar or the home indicator is not cut off.
nonisolated struct TrailingEdgeClip: Shape {
    let layoutDirection: LayoutDirection

    func path(in rect: CGRect) -> Path {
        let x = layoutDirection == .rightToLeft ? rect.minX : rect.minX - rect.width
        return Path(CGRect(x: x, y: rect.minY - rect.height, width: rect.width * 2, height: rect.height * 3))
    }
}
