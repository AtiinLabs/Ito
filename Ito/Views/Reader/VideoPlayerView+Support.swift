import SwiftUI

extension VideoPlayerView {
    /// "12:34", or "1:02:03" past an hour.
    static func formattedTime(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// Restore the display on exit unless its brightness was subsequently changed elsewhere.
final class VideoBrightnessAdjustment {
    let screen: UIScreen
    private var restoreValue: CGFloat
    private var lastSetValue: CGFloat?

    init(screen: UIScreen) {
        self.screen = screen
        restoreValue = screen.brightness
    }

    func set(_ value: CGFloat) {
        if lastSetValue != screen.brightness { restoreValue = screen.brightness }
        screen.brightness = value
        lastSetValue = screen.brightness
    }

    func restore() {
        if lastSetValue == screen.brightness { screen.brightness = restoreValue }
    }
}

struct SurfaceSizeKey: PreferenceKey {
    static let defaultValue = CGSize.zero
    // Views that never set the key contribute `.zero`; keep the size the render surface measured.
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}
