import AVFoundation
import Combine
import SwiftUI
import UIKit

/// The layer draws frames only. SwiftUI owns every playback interaction above it.
struct VideoRenderSurface: UIViewRepresentable {
    let surface: AVPlayerVideoPlaybackSurface
    @Binding var presentationSize: CGSize

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.attach(surface, presentationSize: $presentationSize)
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        view.attach(surface, presentationSize: $presentationSize)
    }

    static func dismantleUIView(_ view: LayerView, coordinator: ()) {
        view.release()
    }

    final class LayerView: UIView {
        private weak var surface: AVPlayerVideoPlaybackSurface?
        private var hostedLayer: CALayer?
        private var presentationSizeSubscription: AnyCancellable?

        override func layoutSubviews() {
            super.layoutSubviews()
            withoutLayerActions { hostedLayer?.frame = bounds }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { surface?.layerDidEnterWindow() }
        }

        /// The surface always aspect-fits; zoom is a scale applied by SwiftUI.
        func attach(_ surface: AVPlayerVideoPlaybackSurface, presentationSize: Binding<CGSize>) {
            if self.surface !== surface {
                self.surface = surface
                surface.onPresentationChange = { [weak self, weak surface] in
                    guard let self, let surface else { return }
                    self.host(surface.presentation)
                }
                presentationSizeSubscription = surface.player.publisher(for: \.currentItem)
                    .map { item -> AnyPublisher<CGSize, Never> in
                        guard let item else { return Just(CGSize.zero).eraseToAnyPublisher() }
                        return item.publisher(for: \.presentationSize).eraseToAnyPublisher()
                    }
                    .switchToLatest()
                    .receive(on: DispatchQueue.main)
                    .sink { size in
                        presentationSize.wrappedValue = size
                    }
            }
            host(surface.presentation)
        }

        /// The coordinator owns both layers. The view only hosts whichever one is presented.
        private func host(_ presentation: AVPlayerVideoPlaybackSurface.Presentation) {
            let content: CALayer
            switch presentation {
            case .sampleBuffer(let displayLayer):
                displayLayer.videoGravity = .resizeAspect
                content = displayLayer
            case .playerLayer(let playerLayer):
                playerLayer.videoGravity = .resizeAspect
                content = playerLayer
            }
            guard hostedLayer !== content else { return }
            hostedLayer?.removeFromSuperlayer()
            hostedLayer = content
            withoutLayerActions {
                content.frame = layer.bounds
                layer.addSublayer(content)
            }
        }

        /// A layer the handoff has already re-parented into its anchor stays there.
        func release() {
            presentationSizeSubscription = nil
            if let hostedLayer, hostedLayer.superlayer === layer {
                hostedLayer.removeFromSuperlayer()
            }
            hostedLayer = nil
            surface = nil
        }
    }
}

private func withoutLayerActions(_ updates: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    updates()
    CATransaction.commit()
}
