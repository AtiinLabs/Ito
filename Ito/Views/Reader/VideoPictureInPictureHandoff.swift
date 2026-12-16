import AVFoundation
import SwiftUI
import UIKit

/// Keeps a detached player's layer on screen while PiP carries the video, and presents the player view again on restore.
@MainActor
final class VideoPictureInPictureHandoff: VideoPlayerPictureInPictureHosting {
    /// Holds the re-parented layer. It is 1×1, clipped, and nearly transparent, so it never shows video.
    private let anchor: UIView = {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.clipsToBounds = true
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        return view
    }()
    private var adopted: VideoPlayerViewModel?

    func adopt(_ viewModel: VideoPlayerViewModel) {
        if let adopted, adopted !== viewModel {
            end()
        }
        adopted = viewModel
        guard let surface = viewModel.playbackSurface as? AVPlayerVideoPlaybackSurface else { return }
        if anchor.superview == nil, let window = Self.keyWindow() {
            window.addSubview(anchor)
        }
        anchor.layer.addSublayer(Self.layer(of: surface.presentation))
    }

    func presentRestored(_ viewModel: VideoPlayerViewModel, completion: @escaping (Bool) -> Void) {
        guard let surface = viewModel.playbackSurface as? AVPlayerVideoPlaybackSurface,
              let presenter = Self.topPresenter()
        else {
            completion(false)
            return
        }
        var settled = false
        let settle: (Bool) -> Void = { [weak surface] restored in
            guard !settled else { return }
            settled = true
            surface?.onLayerEnteredWindow = nil
            completion(restored)
        }
        surface.onLayerEnteredWindow = { settle(true) }
        let host = UIHostingController(rootView: VideoPlayerView(viewModel: viewModel))
        host.modalPresentationStyle = .fullScreen
        presenter.present(host, animated: false) {
            DispatchQueue.main.async { settle(false) }
        }
    }

    func end() {
        let ended = adopted
        adopted = nil
        anchor.layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        ended?.disappear()
    }

    func supersede(by viewModel: VideoPlayerViewModel) {
        guard let adopted else { return }
        if adopted === viewModel {
            self.adopted = nil
        } else {
            end()
        }
    }

    private static func layer(of presentation: AVPlayerVideoPlaybackSurface.Presentation) -> CALayer {
        switch presentation {
        case .sampleBuffer(let displayLayer):
            return displayLayer
        case .playerLayer(let playerLayer):
            return playerLayer
        }
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    private static func topPresenter() -> UIViewController? {
        guard var controller = keyWindow()?.rootViewController else { return nil }
        while let presented = controller.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        guard controller.presentedViewController == nil, !controller.isBeingDismissed else { return nil }
        return controller
    }
}
