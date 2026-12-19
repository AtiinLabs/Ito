import SwiftUI
import UIKit

/// Gives the player's controls equal side margins. A camera can make one side's safe area much wider than the other
/// (the outer display of the iPhone Duo); the narrower side is padded to match, so the controls look centred and still
/// clear the camera, without placing anything around the cutout itself.
struct VideoPlayerSymmetricInsets: ViewModifier {
    @State private var windowInsets = EdgeInsets()

    func body(content: Content) -> some View {
        let padding = Self.padding(leading: windowInsets.leading, trailing: windowInsets.trailing)
        content
            .padding(.leading, padding.leading)
            .padding(.trailing, padding.trailing)
            // The window's insets, not this view's: the padding moves the content off the safe-area edge, and SwiftUI
            // reports no insets to a view that ignores them. A background probe also leaves the player's layout as is.
            .background(WindowSafeAreaProbe { windowInsets = $0 }.allowsHitTesting(false))
    }

    /// Extra padding for each side so both end up as far in as the wider safe-area inset.
    static func padding(leading: CGFloat, trailing: CGFloat) -> (leading: CGFloat, trailing: CGFloat) {
        let side = max(leading, trailing, 0)
        return (side - max(leading, 0), side - max(trailing, 0))
    }
}

/// Reports the hosting window's safe-area insets as leading/trailing, whenever they change (rotation, folding).
private struct WindowSafeAreaProbe: UIViewRepresentable {
    let onChange: (EdgeInsets) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
    }

    final class ProbeView: UIView {
        var onChange: ((EdgeInsets) -> Void)?
        private var reported: EdgeInsets?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        private func report() {
            guard let window else { return }
            let insets = window.safeAreaInsets
            let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let edges = EdgeInsets(
                top: insets.top,
                leading: rightToLeft ? insets.right : insets.left,
                bottom: insets.bottom,
                trailing: rightToLeft ? insets.left : insets.right
            )
            guard edges != reported else { return }
            reported = edges
            // Deferred: state must not change during the layout pass that measured it.
            DispatchQueue.main.async { [weak self] in self?.onChange?(edges) }
        }
    }
}
