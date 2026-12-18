import SwiftUI
import UIKit

@MainActor
struct VideoTimelineSlider: UIViewRepresentable {
    let position: Double
    let range: ClosedRange<Double>
    let onBegan: (Double) -> Void
    let onChanged: (Double) -> Void
    let onEnded: (Double) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            acknowledgedPosition: position,
            onBegan: onBegan,
            onChanged: onChanged,
            onEnded: onEnded,
            onCancelled: onCancelled
        )
    }

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider(frame: .zero)
        slider.isContinuous = true
        slider.accessibilityLabel = String(
            localized: "Playback Position",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Accessibility label for the video timeline slider"
        )
        slider.accessibilityIdentifier = "videoTimeline"
        slider.addTarget(context.coordinator, action: #selector(Coordinator.touchDown(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.touchEnded(_:)), for: [.touchUpInside, .touchUpOutside])
        slider.addTarget(context.coordinator, action: #selector(Coordinator.touchCancelled(_:)), for: .touchCancel)
        update(slider, coordinator: context.coordinator)
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.updateCallbacks(
            onBegan: onBegan,
            onChanged: onChanged,
            onEnded: onEnded,
            onCancelled: onCancelled
        )
        context.coordinator.acknowledgedPosition = position
        guard !context.coordinator.isTracking else {
            context.coordinator.refreshAccessibilityValue(on: slider)
            return
        }
        update(slider, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ slider: UISlider, coordinator: Coordinator) {
        slider.removeTarget(coordinator, action: nil, for: .allEvents)
        coordinator.clearCallbacks()
    }

    private func update(_ slider: UISlider, coordinator: Coordinator) {
        slider.minimumValue = Float(range.lowerBound)
        slider.maximumValue = Float(range.upperBound)
        slider.value = Float(min(max(position, range.lowerBound), range.upperBound))
        coordinator.refreshAccessibilityValue(on: slider)
    }

    final class Coordinator: NSObject {
        private var onBegan: ((Double) -> Void)?
        private var onChanged: ((Double) -> Void)?
        private var onEnded: ((Double) -> Void)?
        private var onCancelled: (() -> Void)?
        private(set) var isTracking = false
        var acknowledgedPosition: Double

        init(
            acknowledgedPosition: Double,
            onBegan: @escaping (Double) -> Void,
            onChanged: @escaping (Double) -> Void,
            onEnded: @escaping (Double) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.acknowledgedPosition = acknowledgedPosition
            self.onBegan = onBegan
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        func updateCallbacks(
            onBegan: @escaping (Double) -> Void,
            onChanged: @escaping (Double) -> Void,
            onEnded: @escaping (Double) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.onBegan = onBegan
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        func clearCallbacks() {
            onBegan = nil
            onChanged = nil
            onEnded = nil
            onCancelled = nil
            isTracking = false
        }

        func refreshAccessibilityValue(on slider: UISlider) {
            let position = isTracking ? Double(slider.value) : acknowledgedPosition
            slider.accessibilityValue = VideoPlayerView.formattedTime(position)
        }

        @objc func touchDown(_ slider: UISlider) {
            guard !isTracking else { return }
            isTracking = true
            refreshAccessibilityValue(on: slider)
            onBegan?(Double(slider.value))
        }

        @objc func valueChanged(_ slider: UISlider) {
            if isTracking {
                refreshAccessibilityValue(on: slider)
                onChanged?(Double(slider.value))
            } else {
                let target = Double(slider.value)
                refreshAccessibilityValue(on: slider)
                onEnded?(target)
            }
        }

        @objc func touchEnded(_ slider: UISlider) {
            guard isTracking else { return }
            let target = Double(slider.value)
            isTracking = false
            refreshAccessibilityValue(on: slider)
            onEnded?(target)
        }

        @objc func touchCancelled(_ slider: UISlider) {
            guard isTracking else { return }
            isTracking = false
            refreshAccessibilityValue(on: slider)
            onCancelled?()
        }
    }
}
