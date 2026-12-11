import AVFoundation
import MediaAccessibility
import SwiftUI
import ito_runner

struct VideoPlayerView: View {
    @StateObject private var viewModel: VideoPlayerViewModel

    @State private var showQualitySelector = false
    @State private var showAudioSelector = false
    @State private var showSubtitleSelector = false
    @State private var subtitleStyle = VideoSubtitleStyle.current()
    @State private var controlsVisible = true
    @State private var controlInteraction: UInt = 0
    @State private var scrubPosition: Double?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .largeTitle) private var errorIconSize: CGFloat = 56

    /// `viewModel` is evaluated once, when SwiftUI first creates this view's state.
    init(viewModel: @autoclosure @escaping () -> VideoPlayerViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch viewModel.loadPhase {
            case .idle, .loading:
                loadingView
            case .failure(let error):
                errorView(error)
            case .content where viewModel.transport.status == .failed:
                errorView(String(localized: "Playback couldn’t continue.", comment: "Error shown when the video player fails after loading a stream"))
            case .content:
                contentView
            }
        }
        .confirmationDialog("Select Quality", isPresented: $showQualitySelector) {
            ForEach(Array(viewModel.videos.enumerated()), id: \.offset) { _, video in
                Button(video.quality) {
                    viewModel.selectVideo(video)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Select Audio Track", isPresented: $showAudioSelector) {
            if let tracks = viewModel.selectedVideo?.audioTracks {
                ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                    Button(track.language) {
                        viewModel.selectAudioTrack(track)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Select Subtitles", isPresented: $showSubtitleSelector) {
            Button("Off") {
                viewModel.selectSubtitle(nil)
            }
            if let subtitles = viewModel.selectedVideo?.subtitles {
                ForEach(Array(subtitles.enumerated()), id: \.offset) { _, subtitle in
                    let title = subtitle.isHardsub
                        ? String(localized: "\(subtitle.language) (Hardsub)", comment: "Subtitle track: language, burned into the video")
                        : String(localized: "\(subtitle.language) (Softsub)", comment: "Subtitle track: language, separate track")
                    Button(title) {
                        viewModel.selectSubtitle(subtitle)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Continue Watching?",
            // The buttons answer the offer; closing the alert by itself never closes the player.
            // Some iOS versions reset this binding before running the tapped button's action,
            // so a setter that closed the player would close it on Continue and Start Over too.
            isPresented: Binding(
                get: { viewModel.resumeOffer != nil },
                set: { _ in }
            )
        ) {
            Button("Continue from \(Self.formattedTime(viewModel.resumeOffer ?? 0))") {
                viewModel.resolveResumeOffer(continueWatching: true)
            }
            Button("Start Over") {
                viewModel.resolveResumeOffer(continueWatching: false)
            }
            // Nothing is playing and the player has no controls yet, so Cancel (also the
            // escape gesture and keyboard) closes it.
            Button("Cancel", role: .cancel) {
                close()
            }
        } message: {
            Text("You stopped this episode at \(Self.formattedTime(viewModel.resumeOffer ?? 0)).")
        }
        .task {
            viewModel.start()
        }
        .onAppear {
            viewModel.appear()
        }
        .onChange(of: viewModel.episode.key) { _ in
            viewModel.episodeDidChange()
        }
        .onDisappear {
            viewModel.disappear()
        }
        .onReceive(NotificationCenter.default.publisher(for: kMACaptionAppearanceSettingsChangedNotification as Notification.Name)) { _ in
            subtitleStyle = VideoSubtitleStyle.current()
        }
        .onChange(of: dynamicTypeSize) { _ in
            subtitleStyle = VideoSubtitleStyle.current()
        }
        .onChange(of: viewModel.transport.itemGeneration) { _ in
            scrubPosition = nil
            revealControls()
        }
        .onChange(of: viewModel.transport.wantsPlayback) { wantsPlayback in
            if !wantsPlayback { revealControls() }
        }
        .onChange(of: voiceOverEnabled) { enabled in
            if enabled { revealControls() }
        }
        .onChange(of: switchControlEnabled) { enabled in
            if enabled { revealControls() }
        }
        .task(id: autoHideKey) {
            guard autoHideKey != nil else { return }
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                try Task.checkCancellation()
            } catch {
                return
            }
            guard autoHideKey != nil else { return }
            setControlsVisible(false)
        }
    }

    /// "12:34", or "1:02:03" past an hour.
    static func formattedTime(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                .scaleEffect(1.5)
            Text("Extracting Video Streams...")
                .foregroundColor(.white)
        }
    }

    private func errorView(_ error: String) -> some View {
        VStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: errorIconSize))
                .foregroundColor(.yellow)
            Text("Error Loading Video")
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(.white)
            Text(error)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Button("Close") {
                close()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(Color.white.opacity(0.2))
            .foregroundColor(.white)
            .cornerRadius(8)
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if let surface = viewModel.playbackSurface as? AVPlayerVideoPlaybackSurface,
           let video = viewModel.selectedVideo {
            ZStack {
                VideoRenderSurface(player: surface.player)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                surfaceToggle
                subtitleOverlay
                if controlsVisible {
                    controlsOverlay(video: video)
                        .transition(.opacity)
                }
                if let segment = viewModel.activeSkipSegment, scrubPosition == nil {
                    skipOverlay(segment)
                }
            }
        } else if viewModel.resumeOffer != nil {
            // Nothing plays until Continue or Start Over is chosen.
            Color.clear
        } else {
            Text("No playable streams found.")
                .foregroundColor(.white)
        }
    }

    private var subtitleOverlay: some View {
        VStack {
            Spacer()
            if let subtitleText = viewModel.currentSubtitleText {
                let edgeShadow = subtitleStyle.edgeShadow
                Text(subtitleText)
                    .font(Font(subtitleStyle.font))
                    .foregroundColor(subtitleStyle.foregroundColor)
                    .multilineTextAlignment(.center)
                    .shadow(
                        color: edgeShadow?.color ?? .clear,
                        radius: edgeShadow?.radius ?? 0,
                        x: edgeShadow?.x ?? 0,
                        y: edgeShadow?.y ?? 0
                    )
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(subtitleStyle.backgroundColor)
                    .cornerRadius(subtitleStyle.windowCornerRadius)
                    .padding(4)
                    .background(subtitleStyle.windowColor)
                    .cornerRadius(subtitleStyle.windowCornerRadius)
                    .padding(.horizontal, 16)
                    .padding(.bottom, controlsVisible ? 128 : 28)
            }
        }
        .allowsHitTesting(false)
    }

    private var autoHideKey: UInt? {
        guard controlsVisible, viewModel.transport.status == .playing,
              scrubPosition == nil, !showQualitySelector, !showAudioSelector, !showSubtitleSelector,
              viewModel.resumeOffer == nil, !voiceOverEnabled, !switchControlEnabled, scenePhase == .active else { return nil }
        return controlInteraction
    }

    private var surfaceToggle: some View {
        Button {
            setControlsVisible(!controlsVisible)
        } label: {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(controlsVisible
            ? Text("Hide Playback Controls", comment: "Accessibility action on the video surface")
            : Text("Show Playback Controls", comment: "Accessibility action on the video surface"))
        .accessibilityIdentifier("videoControlsToggle")
    }

    private func setControlsVisible(_ visible: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            controlsVisible = visible
        }
    }

    private func revealControls() {
        controlInteraction &+= 1
        setControlsVisible(true)
    }

    private func controlsOverlay(video: Anime.Video) -> some View {
        VStack(spacing: 0) {
            toolbar(video: video)
                .background(alignment: .top) {
                    LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                }
            Spacer(minLength: 0)
            transportBar
                .background(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func toolbar(video: Anime.Video) -> some View {
        HStack(spacing: 8) {
            Button(action: close) {
                Label("Close", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("videoClose")
            Spacer(minLength: 0)
            if let tracks = video.audioTracks, tracks.count > 1 {
                Button {
                    revealControls()
                    showAudioSelector = true
                } label: {
                    Label(
                        viewModel.selectedAudioTrack?.language ?? String(localized: "Audio", comment: "Audio track button when no track is selected"),
                        systemImage: "speaker.wave.2"
                    )
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                }
            }
            if let subtitles = video.subtitles, !subtitles.isEmpty {
                Button {
                    revealControls()
                    showSubtitleSelector = true
                } label: {
                    Label(
                        viewModel.selectedSubtitle?.language ?? String(localized: "Subtitles", comment: "Subtitle button when no subtitle is selected"),
                        systemImage: "captions.bubble"
                    )
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                }
            }
            if viewModel.videos.count > 1 {
                Button {
                    revealControls()
                    showQualitySelector = true
                } label: {
                    Text(video.quality)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    private var transportBar: some View {
        let state = viewModel.transport
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button {
                    viewModel.togglePlayback()
                    revealControls()
                } label: {
                    let symbol = state.wantsPlayback ? "pause.fill" : "play.fill"
                    Image(systemName: symbol)
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.wantsPlayback
                    ? Text("Pause", comment: "Pauses video playback")
                    : Text("Play", comment: "Starts or resumes video playback"))
                .accessibilityIdentifier("videoPlayPause")
                .keyboardShortcut(.space, modifiers: [])
                if state.status == .waiting {
                    ProgressView()
                        .tint(.white)
                }
                if let range = state.seekableRange {
                    timeline(range: range)
                }
            }
            HStack {
                Text(Self.formattedTime(scrubPosition ?? state.position))
                Spacer()
                if let duration = state.duration {
                    Text(Self.formattedTime(duration))
                }
            }
            .font(.caption.monospacedDigit())
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func timeline(range: ClosedRange<Double>) -> some View {
        Slider(
            value: Binding(
                get: { min(max(scrubPosition ?? viewModel.transport.position, range.lowerBound), range.upperBound) },
                set: { position in
                    if scrubPosition != nil {
                        scrubPosition = position
                    } else {
                        viewModel.seek(to: position)
                        revealControls()
                    }
                }
            ),
            in: range
        ) {
            Text("Playback Position", comment: "Accessibility label for the video timeline slider")
        } onEditingChanged: { editing in
            if editing {
                scrubPosition = viewModel.transport.position
            } else if let position = scrubPosition {
                scrubPosition = nil
                viewModel.seek(to: position)
            }
            revealControls()
        }
        .accessibilityValue(Text(Self.formattedTime(scrubPosition ?? viewModel.transport.position)))
        .accessibilityIdentifier("videoTimeline")
    }

    private func skipOverlay(_ segment: AniSkipSegment) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    viewModel.skip(segment)
                    revealControls()
                } label: {
                    Label {
                        switch segment.kind {
                        case .intro:
                            Text("Skip Intro", comment: "Button that seeks to the end of an anime opening")
                        case .outro:
                            Text("Skip Outro", comment: "Button that seeks to the end of an anime ending")
                        }
                    } icon: {
                        Image(systemName: "forward.end.fill")
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.8), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("videoSkipSegment")
            }
            .padding(.trailing, 16)
            .padding(.bottom, controlsVisible ? 86 : 24)
        }
    }

    private func close() {
        viewModel.close()
        dismiss()
    }
}

/// The layer draws frames only. SwiftUI owns every playback interaction above it.
private struct VideoRenderSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }

    static func dismantleUIView(_ view: LayerView, coordinator: ()) {
        view.playerLayer.player = nil
    }

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }

        var playerLayer: AVPlayerLayer {
            // `layerClass` fixes the backing layer to AVPlayerLayer for every instance.
            // swiftlint:disable:next force_cast
            layer as! AVPlayerLayer
        }
    }
}
