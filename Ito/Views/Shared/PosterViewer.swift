import Combine
import Nuke
import NukeUI
import Photos
import SwiftUI
import UIKit

/// Saves an image at its original size to the photo library, asking only for add-only access. Nonisolated: Photos
/// runs the change block on its own queue, so it must not inherit the main actor.
nonisolated enum PosterSaver {
    enum Failure: Error {
        case denied
    }

    static func save(_ request: ImageRequest) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw Failure.denied }
        let image = try await ImagePipeline.shared.image(for: request)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    /// Short, user-facing result text.
    static func message(for result: Result<Void, Error>) -> String {
        switch result {
        case .success:
            return String(localized: "Saved to Photos", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Confirmation after a poster image was saved to the photo library.")
        case .failure(Failure.denied):
            return String(
                localized: "Allow Ito to add photos in Settings to save images.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Shown when saving a poster fails because photo library access was denied."
            )
        case .failure:
            return String(localized: "Couldn't save the image.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when saving a poster to the photo library fails.")
        }
    }
}

/// Runs a save and exposes its outcome: a success clears itself after a moment, a failure stays until dismissed.
@MainActor
final class PosterSaveModel: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var succeeded = false
    @Published var failureShown = false
    @Published private(set) var isSaving = false
    private var clearTask: Task<Void, Never>?

    func save(_ request: ImageRequest) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            let result: Result<Void, Error>
            do {
                try await PosterSaver.save(request)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            isSaving = false
            show(PosterSaver.message(for: result), success: (try? result.get()) != nil)
        }
    }

    private func show(_ text: String, success: Bool) {
        UINotificationFeedbackGenerator().notificationOccurred(success ? .success : .error)
        message = text
        succeeded = success
        clearTask?.cancel()
        guard success else {
            failureShown = true
            return
        }
        UIAccessibility.post(notification: .announcement, argument: text)
        clearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.message = nil
            self?.succeeded = false
        }
    }
}

/// A checkmark badge for a successful save, sized to sit on a small poster.
struct PosterSavedBadge: View {
    let visible: Bool

    var body: some View {
        if visible {
            Image(systemName: "checkmark")
                .font(.title2.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 56, height: 56)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.7)))
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// The alert for a failed save; its text says what went wrong.
    func posterSaveFailureAlert(_ saver: PosterSaveModel) -> some View {
        alert(
            Text("Couldn't Save", comment: "Title of the alert shown when saving a poster to the photo library fails."),
            isPresented: Binding(get: { saver.failureShown }, set: { saver.failureShown = $0 }),
            actions: { Button("OK", role: .cancel) {} },
            message: { Text(verbatim: saver.message ?? "") }
        )
    }
}

/// A small capsule that reports the outcome of a save.
struct PosterSaveToast: View {
    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color.black.opacity(0.8)))
                .transition(.opacity)
                .accessibilityHidden(true)
        }
    }
}

/// The poster at its original size over black, with native pinch and double-tap zoom. Press and hold to save.
struct PosterViewer: View {
    let request: ImageRequest
    let title: String

    @Environment(\.dismiss) private var dismiss
    @StateObject private var saver = PosterSaveModel()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LazyImage(request: request) { state in
                if let image = state.imageContainer?.image {
                    ZoomableImage(image: image)
                        .contextMenu { saveButton }
                        .accessibilityElement()
                        .accessibilityLabel(Text("Poster for \(title)", comment: "VoiceOver label of the full-size poster. The placeholder is the series title."))
                        .accessibilityAddTraits(.isImage)
                        .accessibilityAction(named: Text("Save to Photos", comment: "Saves the poster image to the photo library.")) {
                            saver.save(request)
                        }
                } else if state.error != nil {
                    Label {
                        Text("Couldn't load the poster.", comment: "Shown in the full-size poster view when the image fails to load.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .foregroundColor(.white.opacity(0.8))
                } else {
                    ProgressView().tint(.white)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white.opacity(0.15)))
            }
            .accessibilityLabel(Text("Close", comment: "Closes the full-size poster view."))
            .padding(16)
        }
        .overlay(alignment: .bottom) {
            PosterSaveToast(message: saver.succeeded ? saver.message : nil)
                .padding(.bottom, 32)
                .animation(.easeInOut(duration: 0.2), value: saver.message)
        }
        .posterSaveFailureAlert(saver)
        .preferredColorScheme(.dark)
    }

    private var saveButton: some View {
        Button {
            saver.save(request)
        } label: {
            Label {
                Text("Save to Photos", comment: "Saves the poster image to the photo library.")
            } icon: {
                Image(systemName: "square.and.arrow.down")
            }
        }
    }
}

/// A UIScrollView-backed image with pinch and double-tap zoom.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .clear
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor)
        ])
        context.coordinator.imageView = imageView
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func toggleZoom(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? UIScrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(width: scrollView.bounds.width / 2.5, height: scrollView.bounds.height / 2.5)
                scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}
