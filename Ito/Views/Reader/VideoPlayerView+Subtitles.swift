import SwiftUI
import ito_runner

/// The aspect-fit picture rect of the video surface in global coordinates; nil until the video size is known.
struct VideoPictureRectKey: PreferenceKey {
    static let defaultValue: CGRect? = nil

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let next = nextValue() { value = next }
    }
}

extension VideoPlayerView {
    /// The aspect-fit picture of a video of `presentation` size, centred in `frame` and scaled by `zoom` about its centre.
    static func pictureRect(frame: CGRect, presentation: CGSize, zoom: CGFloat) -> CGRect? {
        guard presentation.width > 0, presentation.height > 0, frame.width > 0, frame.height > 0 else { return nil }
        let fitScale = min(frame.width / presentation.width, frame.height / presentation.height)
        let width = presentation.width * fitScale * zoom
        let height = presentation.height * fitScale * zoom
        return CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

    var effectiveSubtitleStyle: VideoSubtitleStyle { resolvedSubtitleStyle ?? subtitleStyle }

    /// Cues are positioned on the aspect-fit picture, which the surface reports in global coordinates.
    var subtitleOverlay: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            VideoSubtitleOverlay(
                cues: viewModel.currentSubtitleCues,
                style: effectiveSubtitleStyle,
                controlsVisible: controlsVisible,
                bottomClearance: bottomButtonVisible ? skipButtonBottomPadding + 44 + 8 : 0,
                videoRect: videoPictureRect?.offsetBy(dx: -origin.x, dy: -origin.y)
            )
        }
        .allowsHitTesting(false)
    }

    private var bottomButtonVisible: Bool {
        !screenLocked && scrubPosition == nil && (viewModel.activeSkipSegment != nil || viewModel.upNextOffer != nil)
    }

    func persistSubtitleAppearance() {
        guard subtitleAppearanceDirty else { return }
        viewModel.saveSubtitleAppearance(subtitleAppearanceValue.rawValue)
    }

    func refreshSubtitleStyle() {
        let style = VideoSubtitleStyle.current()
        subtitleStyle = style
        resolvedSubtitleStyle = style.applying(subtitleAppearanceValue)
    }

    var subtitleAppearanceSheet: some View {
        NavigationView {
            VideoSubtitleAppearanceView(appearance: subtitleAppearance)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showSubtitleAppearance = false }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }

    /// The non-modal subtitle banner: a kept-or-undo automatic choice, or found subtitles to show. Sits at the top of the video, below the top bar.
    func subtitleBannerOverlay(onShowSubtitles: @escaping () -> Void) -> some View {
        VStack {
            if viewModel.subtitleFinderState != .hidden {
                SubtitleAutoPickBanner(
                    state: viewModel.subtitleFinderState,
                    onKeep: { viewModel.acceptAutomaticSubtitle() },
                    onUndo: { viewModel.dismissAutomaticSubtitle() },
                    onShow: onShowSubtitles
                )
                .frame(maxWidth: 560)
                // The player is always dark; keep the banner's text light on its material.
                .environment(\.colorScheme, .dark)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        // Below the top bar while it shows, so the banner never covers its buttons.
        .padding(.top, controlsVisible ? Self.bannerTopInsetBelowControls : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.easeOut(duration: 0.2), value: viewModel.subtitleFinderState)
        .animation(.easeOut(duration: 0.2), value: controlsVisible)
    }

    /// Height of the top control bar plus a small gap.
    static var bannerTopInsetBelowControls: CGFloat { 64 }
}
