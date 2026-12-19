import SwiftUI
import UIKit

@MainActor
struct VideoSurfaceGestures: UIViewRepresentable {
    enum Side {
        case left
        case right
    }

    enum Event {
        case tap
        case doubleTap(Side)
        /// A double tap in the middle third toggles between fitting and filling the screen.
        case doubleTapCenter
        case hold(Bool)
        case pinchBegan
        case pinchChanged(CGFloat)
        case pinchEnded(cancelled: Bool)
        case dragBegan(Side, UIScreen?)
        case dragChanged(CGFloat)
        case dragEnded
    }

    let enabled: Bool
    let controlsVisible: Bool
    let onEvent: (Event) -> Void

    func makeUIView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.onEvent = onEvent
        view.isUserInteractionEnabled = enabled
        view.isAccessibilityElement = enabled
        view.accessibilityLabel = controlsVisible
            ? String(localized: "Hide Playback Controls", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Accessibility action on the video surface")
            : String(localized: "Show Playback Controls", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Accessibility action on the video surface")
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.onEvent = nil
    }

    final class Surface: UIView {
        var onEvent: ((Event) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = true
            accessibilityIdentifier = "videoControlsToggle"
            accessibilityTraits = .button

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(tap))
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            singleTap.require(toFail: doubleTap)
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(hold(_:)))
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
            let drag = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
            drag.maximumNumberOfTouches = 1
            for gesture in [singleTap, doubleTap, hold, pinch, drag] as [UIGestureRecognizer] {
                addGestureRecognizer(gesture)
            }
        }

        required init?(coder: NSCoder) { return nil }

        override func accessibilityActivate() -> Bool {
            guard let onEvent else { return false }
            onEvent(.tap)
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let drag = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = drag.velocity(in: self)
            return abs(velocity.y) > abs(velocity.x)
        }

        private func side(at location: CGPoint) -> Side {
            location.x < bounds.midX ? .left : .right
        }

        @objc private func tap() {
            onEvent?(.tap)
        }

        @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
            let x = gesture.location(in: self).x
            let third = bounds.width / 3
            if x < bounds.minX + third {
                onEvent?(.doubleTap(.left))
            } else if x > bounds.maxX - third {
                onEvent?(.doubleTap(.right))
            } else {
                onEvent?(.doubleTapCenter)
            }
        }

        @objc private func hold(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: onEvent?(.hold(true))
            case .ended, .cancelled, .failed: onEvent?(.hold(false))
            default: break
            }
        }

        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began: onEvent?(.pinchBegan)
            case .changed: onEvent?(.pinchChanged(gesture.scale))
            case .ended: onEvent?(.pinchEnded(cancelled: false))
            case .cancelled, .failed: onEvent?(.pinchEnded(cancelled: true))
            default: break
            }
        }

        @objc private func drag(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                let translation = gesture.translation(in: self)
                let location = gesture.location(in: self)
                let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
                onEvent?(.dragBegan(side(at: start), window?.windowScene?.screen))
            case .changed:
                onEvent?(.dragChanged(-gesture.translation(in: self).y / max(1, bounds.height * 0.7)))
            case .ended, .cancelled, .failed:
                onEvent?(.dragEnded)
            default:
                break
            }
        }
    }
}
