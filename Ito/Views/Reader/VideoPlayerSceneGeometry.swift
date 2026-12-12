import SwiftUI
import UIKit

/// Minimal scene-local orientation surface, injectable without constructing a UIKit scene.
@MainActor
protocol VideoPlayerSceneTarget: AnyObject {
    var interfaceOrientation: UIInterfaceOrientation { get }
    func requestVideoOrientation(
        _ mask: UIInterfaceOrientationMask,
        onDenied: @escaping @MainActor () -> Void
    )
}

extension UIWindowScene: VideoPlayerSceneTarget {
    func requestVideoOrientation(
        _ mask: UIInterfaceOrientationMask,
        onDenied: @escaping @MainActor () -> Void
    ) {
        guard #available(iOS 16.0, *) else {
            onDenied()
            return
        }
        requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in
            Task { @MainActor in onDenied() }
        }
    }
}

/// Requests scene-local orientation changes for a video player without changing app-wide policy.
@MainActor
final class VideoPlayerSceneGeometry {
    enum RequestOutcome: Sendable {
        /// UIKit accepted the request for processing; this does not confirm the scene rotated.
        case requested
        /// UIKit reported that the request could not be applied.
        case denied
        /// No attached scene, no captured restore orientation, or an OS without the request API.
        case unavailable
    }

    typealias Completion = @MainActor @Sendable (RequestOutcome) -> Void

    private weak var sceneTarget: (any VideoPlayerSceneTarget)?
    var screen: UIScreen? { (sceneTarget as? UIWindowScene)?.screen }
    private var originalOrientation: UIInterfaceOrientation?
    private var requestID: UInt = 0

    /// Requests either landscape orientation in the scene currently attached to the bridge.
    /// The completion reports `.requested` immediately; UIKit can later report `.denied`.
    /// A later denial is suppressed after the bridge detaches or another request supersedes it.
    func enterFullscreen(completion: Completion? = nil) {
        requestID &+= 1
        guard #available(iOS 16.0, *), let sceneTarget else {
            completion?(.unavailable)
            return
        }

        if originalOrientation == nil {
            originalOrientation = Self.mask(for: sceneTarget.interfaceOrientation) == nil
                ? nil
                : sceneTarget.interfaceOrientation
        }

        guard originalOrientation != nil else {
            completion?(.unavailable)
            return
        }

        let id = requestID
        sceneTarget.requestVideoOrientation(.landscape) { [weak self, weak sceneTarget] in
            guard let self,
                  let sceneTarget,
                  self.requestID == id,
                  self.sceneTarget === sceneTarget else { return }
            completion?(.denied)
        }
        completion?(.requested)
    }

    /// Requests restoration to the exact interface orientation observed before entering landscape.
    func exitFullscreen(completion: Completion? = nil) {
        requestID &+= 1
        guard #available(iOS 16.0, *),
              let sceneTarget,
              let originalOrientation,
              let orientationMask = Self.mask(for: originalOrientation) else {
            completion?(.unavailable)
            return
        }

        let id = requestID
        sceneTarget.requestVideoOrientation(orientationMask) { [weak self, weak sceneTarget] in
            guard let self,
                  let sceneTarget,
                  self.requestID == id,
                  self.sceneTarget === sceneTarget else { return }
            completion?(.denied)
        }
        completion?(.requested)
    }

    func attach(to newScene: (any VideoPlayerSceneTarget)?) {
        guard sceneTarget !== newScene else { return }
        let previousScene = sceneTarget
        sceneTarget = newScene
        requestID &+= 1

        if let previousScene {
            restore(originalOrientation, in: previousScene)
        }
        originalOrientation = nil
    }

    func detach(from scene: (any VideoPlayerSceneTarget)?) {
        guard let scene, sceneTarget === scene else { return }
        requestID &+= 1
        sceneTarget = nil
        restore(originalOrientation, in: scene)
        originalOrientation = nil
    }

    private func restore(_ orientation: UIInterfaceOrientation?, in scene: any VideoPlayerSceneTarget) {
        guard #available(iOS 16.0, *),
              let orientation,
              let orientationMask = Self.mask(for: orientation) else { return }
        scene.requestVideoOrientation(orientationMask, onDenied: {})
    }

    private static func mask(for orientation: UIInterfaceOrientation) -> UIInterfaceOrientationMask? {
        switch orientation {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .unknown: nil
        @unknown default: nil
        }
    }
}

/// Attach this in the player view hierarchy to bind the advisor to its actual window scene.
struct VideoPlayerSceneGeometryBridge: UIViewRepresentable {
    let geometry: VideoPlayerSceneGeometry

    func makeUIView(context: Context) -> SceneView {
        let view = SceneView()
        view.geometry = geometry
        view.attach(to: view.window?.windowScene)
        return view
    }

    func updateUIView(_ view: SceneView, context: Context) {
        view.geometry = geometry
        view.attach(to: view.window?.windowScene)
    }

    static func dismantleUIView(_ view: SceneView, coordinator: ()) {
        view.geometry?.detach(from: view.attachedScene)
        view.geometry = nil
        view.attachedScene = nil
    }

    final class SceneView: UIView {
        weak var geometry: VideoPlayerSceneGeometry?
        weak var attachedScene: UIWindowScene?

        func attach(to scene: UIWindowScene?) {
            attachedScene = scene
            geometry?.attach(to: scene)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach(to: window?.windowScene)
        }
    }
}
