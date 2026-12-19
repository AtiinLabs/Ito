import SwiftUI

/// Gives the player's controls equal side margins. In landscape a camera can make one side's safe area much wider than
/// the other (the outer display of the iPhone Duo); the narrower side is padded to match, so the controls look centred
/// and still clear the camera, without placing anything around the cutout itself.
struct VideoPlayerSymmetricInsets: ViewModifier {
    @State private var safeArea = EdgeInsets()

    func body(content: Content) -> some View {
        let padding = Self.padding(leading: safeArea.leading, trailing: safeArea.trailing)
        content
            .padding(.leading, padding.leading)
            .padding(.trailing, padding.trailing)
            // Measured behind the content rather than by wrapping it, so the player's layout tree is unchanged. A side
            // the padding moves off the safe-area edge reads as zero, which only happens on the side without a camera.
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: SafeAreaKey.self, value: proxy.safeAreaInsets)
                }
                .ignoresSafeArea()
            )
            .onPreferenceChange(SafeAreaKey.self) { safeArea = $0 }
    }

    /// Extra padding for each side so both end up as far in as the wider safe-area inset.
    static func padding(leading: CGFloat, trailing: CGFloat) -> (leading: CGFloat, trailing: CGFloat) {
        let side = max(leading, trailing, 0)
        return (side - max(leading, 0), side - max(trailing, 0))
    }

    private struct SafeAreaKey: PreferenceKey {
        static let defaultValue = EdgeInsets()

        static func reduce(value: inout EdgeInsets, nextValue: () -> EdgeInsets) {
            value = nextValue()
        }
    }
}
