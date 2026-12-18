import SwiftUI

extension VideoPlayerView {
    static let maxVideoZoom: CGFloat = 3
    /// A pinch within this distance of fill snaps to fill.
    static let fillSnapTolerance: CGFloat = 0.04

    static func fillScale(bounds: CGSize, presentation: CGSize) -> CGFloat {
        guard presentation.width > 0, presentation.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        let fitScale = min(bounds.width / presentation.width, bounds.height / presentation.height)
        let fit = CGSize(width: presentation.width * fitScale, height: presentation.height * fitScale)
        return min(max(bounds.width / fit.width, bounds.height / fit.height), maxVideoZoom)
    }
}
