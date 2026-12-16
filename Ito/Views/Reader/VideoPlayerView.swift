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
    @State private var subtitleAppearanceValue = VideoSubtitleAppearance.systemDefault
    @State private var resolvedSubtitleStyle: VideoSubtitleStyle?
    @State private var subtitleAppearanceDirty = false
    @State private var showPlaybackSettings = false
    @State private var showEpisodes = false
    @State private var sceneGeometry = VideoPlayerSceneGeometry()
    @State private var landscapeRequested = false
    @State private var rotationUnavailable = false
    @State private var thumbnail: CGImage?

    private var subtitleAppearance: Binding<VideoSubtitleAppearance> {
        Binding(
            get: { subtitleAppearanceValue },
            set: {
                subtitleAppearanceValue = $0
                resolvedSubtitleStyle = subtitleStyle.applying($0)
                subtitleAppearanceDirty = true
            }
        )
    }

    private struct ResumePrompt {
        let visit: UUID
        let time: Double
    }

    private var resumePrompt: ResumePrompt? {
        guard let visit = viewModel.resumeOfferVisit, let time = viewModel.resumeOffer else { return nil }
        return ResumePrompt(visit: visit, time: time)
    }
    @State private var controlsVisible = true
    @State private var controlInteraction: UInt = 0
    @State private var scrubPosition: Double?
    @State private var screenLocked = false
    @State private var videoZoom: CGFloat = 1
    @State private var fillsVideo = false
    @State private var videoPresentationSize: CGSize = .zero
    @State private var surfaceSize: CGSize = .zero
    @State private var showSubtitleAppearance = false
    @State private var subtitleAppearanceRequested = false
    @State private var gesture: SurfaceInteraction?
    @State private var brightnessAdjustment: VideoBrightnessAdjustment?
    @State private var seekFeedback: SeekFeedback?

    private enum SurfaceInteraction {
        case boost
        case pinch(initialZoom: CGFloat, initialFillsVideo: Bool)
        case level(side: VideoSurfaceGestures.Side, initial: CGFloat, current: CGFloat)
    }

    private struct SeekFeedback: Identifiable {
        let id = UUID()
        let side: VideoSurfaceGestures.Side
        let target: Double
    }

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
            if let surface = renderSurface {
                fullBleedSurface(surface)
            }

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
        .onPreferenceChange(SurfaceSizeKey.self) { surfaceSize = $0 }
        .onChange(of: surfaceSize) { _ in refitFilledVideo() }
        .onChange(of: videoPresentationSize) { _ in refitFilledVideo() }
        .overlay(alignment: .top) {
            if recoveryNavigationNeeded {
                HStack(spacing: 4) { navigationControls }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
            }
        }
        .background(VideoPlayerSceneGeometryBridge(geometry: sceneGeometry))
        .statusBar(hidden: true)
        .sheet(isPresented: $showPlaybackSettings) { playbackSettings }
        .sheet(isPresented: $showSubtitleAppearance) { subtitleAppearanceSheet }
        .onChange(of: showSubtitleAppearance) { presented in
            if !presented { persistSubtitleAppearance() }
        }
        .sheet(isPresented: $showEpisodes) { episodeSelector }
        .alert("Couldn't Save Subtitle Appearance", isPresented: $viewModel.subtitleAppearanceSaveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your changes apply to this playback, but could not be saved. Open Playback Settings and try again.")
        }
        .alert("Error Loading Video", isPresented: $viewModel.englishAudioUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(VideoAudioSelectionError.englishUnavailable.localizedDescription)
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
            Button("Subtitle Appearance") {
                subtitleAppearanceRequested = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: showSubtitleSelector) { _ in presentPendingSubtitleAppearance() }
        .onChange(of: subtitleAppearanceRequested) { _ in presentPendingSubtitleAppearance() }
        .alert(
            "Continue Watching?",
            // The buttons answer the offer; closing the alert by itself never closes the player.
            // Some iOS versions reset this binding before running the tapped button's action,
            // so a setter that closed the player would close it on Continue and Start Over too.
            isPresented: Binding(
                get: { viewModel.resumeOffer != nil },
                set: { _ in }
            ),
            presenting: resumePrompt
        ) { prompt in
            Button("Continue from \(Self.formattedTime(prompt.time))") {
                viewModel.resolveResumeOffer(continueWatching: true, visit: prompt.visit)
            }
            Button("Start Over") {
                viewModel.resolveResumeOffer(continueWatching: false, visit: prompt.visit)
            }
            // Nothing is playing and the player has no controls yet, so Cancel (also the
            // escape gesture and keyboard) closes it.
            Button("Cancel", role: .cancel) {
                guard viewModel.resumeOfferVisit == prompt.visit else { return }
                close()
            }
        } message: { prompt in
            Text("You stopped this episode at \(Self.formattedTime(prompt.time)).")
        }
        .task {
            viewModel.start()
        }
        .onAppear {
            viewModel.appear()
            viewModel.playbackCoordinator.setThumbnailActive(scenePhase == .active)
            if !subtitleAppearanceDirty {
                subtitleAppearanceValue = VideoSubtitleAppearance(rawValue: viewModel.subtitleAppearanceRaw)
            }
            refreshSubtitleStyle()
            viewModel.setSubtitleBurnInStyle(effectiveSubtitleStyle)
        }
        .onDisappear {
            persistSubtitleAppearance()
            endSurfaceInteraction(restoreBrightness: true)
            viewModel.presentationDidEnd()
            sceneGeometry.exitFullscreen()
        }
        .onReceive(NotificationCenter.default.publisher(for: kMACaptionAppearanceSettingsChangedNotification as Notification.Name)) { _ in
            refreshSubtitleStyle()
        }
        .onChange(of: dynamicTypeSize) { _ in
            refreshSubtitleStyle()
        }
        .onChange(of: effectiveSubtitleStyle) { viewModel.setSubtitleBurnInStyle($0) }
        .onReceive(viewModel.$subtitleAppearanceRaw) { rawValue in
            let appearance = VideoSubtitleAppearance(rawValue: rawValue)
            if appearance == subtitleAppearanceValue { subtitleAppearanceDirty = false }
            if !subtitleAppearanceDirty, appearance != subtitleAppearanceValue {
                subtitleAppearanceValue = appearance
                resolvedSubtitleStyle = subtitleStyle.applying(appearance)
            }
        }
        .onChange(of: showPlaybackSettings) { presented in
            if !presented { persistSubtitleAppearance() }
        }
        .onChange(of: viewModel.transport.itemGeneration) { _ in
            scrubPosition = nil
            thumbnail = nil
            viewModel.playbackCoordinator.cancelThumbnail()
            endSurfaceInteraction()
            seekFeedback = nil
            revealControls()
        }
        .onChange(of: viewModel.transport.wantsPlayback) { wantsPlayback in
            if !wantsPlayback {
                if case .boost = gesture { endSurfaceInteraction() }
                if !screenLocked { revealControls() }
            }
        }
        .onChange(of: scenePhase) { phase in
            viewModel.playbackCoordinator.setThumbnailActive(phase == .active)
            if phase != .active {
                endSurfaceInteraction(restoreBrightness: true)
                thumbnail = nil
                viewModel.playbackCoordinator.cancelThumbnail()
            }
        }
        .onChange(of: voiceOverEnabled) { enabled in
            if enabled, !screenLocked { revealControls() }
        }
        .onChange(of: switchControlEnabled) { enabled in
            if enabled, !screenLocked { revealControls() }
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
        .task(id: seekFeedback?.id) {
            guard let id = seekFeedback?.id else { return }
            do {
                try await Task.sleep(nanoseconds: 800_000_000)
            } catch {
                return
            }
            if seekFeedback?.id == id { seekFeedback = nil }
        }
        .task(id: thumbnailRequest) {
            thumbnail = nil
            guard let request = thumbnailRequest else {
                viewModel.playbackCoordinator.cancelThumbnail()
                return
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return
            }
            viewModel.playbackCoordinator.requestThumbnail(at: request.time) { image in
                guard thumbnailRequest == request else { return }
                thumbnail = image
            }
        }
    }

    private var recoveryNavigationNeeded: Bool {
        switch viewModel.loadPhase {
        case .idle, .loading, .failure:
            return true
        case .content:
            return viewModel.transport.status == .failed
                || !(viewModel.playbackSurface is AVPlayerVideoPlaybackSurface)
                || viewModel.selectedVideo == nil
        }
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
            if viewModel.videos.count > 1 {
                Button("Select Quality") { showQualitySelector = true }
            }
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if let surface = renderSurface, let video = viewModel.selectedVideo {
            ZStack {
                if viewModel.pictureInPictureState.isActive {
                    pictureInPictureOverlay { viewModel.stopPictureInPicture() }
                } else {
                    VideoSurfaceGestures(enabled: !screenLocked && scenePhase == .active, controlsVisible: controlsVisible) {
                        handleSurfaceEvent($0, surface: surface)
                    }
                    subtitleOverlay
                    if screenLocked {
                        unlockOverlay
                    } else if controlsVisible {
                        controlsOverlay(video: video)
                            .transition(.opacity)
                    }
                    if !screenLocked, let segment = viewModel.activeSkipSegment, scrubPosition == nil {
                        skipOverlay(segment)
                    }
                    gestureFeedback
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

    /// The surface that paints the video, present only once playback content is ready.
    private var renderSurface: AVPlayerVideoPlaybackSurface? {
        guard case .content = viewModel.loadPhase, viewModel.transport.status != .failed, viewModel.selectedVideo != nil else { return nil }
        return viewModel.playbackSurface as? AVPlayerVideoPlaybackSurface
    }

    /// Sized to the whole screen and placed outside the safe area, so the picture reaches the screen edges.
    private func fullBleedSurface(_ surface: AVPlayerVideoPlaybackSurface) -> some View {
        GeometryReader { proxy in
            VideoRenderSurface(surface: surface, presentationSize: $videoPresentationSize)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(videoZoom)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .preference(key: SurfaceSizeKey.self, value: proxy.size)
        }
        .ignoresSafeArea()
    }

    private var effectiveSubtitleStyle: VideoSubtitleStyle { resolvedSubtitleStyle ?? subtitleStyle }

    private var subtitleOverlay: some View {
        let style = effectiveSubtitleStyle
        return VStack {
            Spacer()
            if let subtitleText = viewModel.currentSubtitleText {
                let edgeShadow = style.edgeShadow
                Text(subtitleText)
                    .font(Font(style.font))
                    .foregroundColor(style.foregroundColor)
                    .multilineTextAlignment(.center)
                    .shadow(
                        color: edgeShadow?.color ?? .clear,
                        radius: edgeShadow?.radius ?? 0,
                        x: edgeShadow?.x ?? 0,
                        y: edgeShadow?.y ?? 0
                    )
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(style.backgroundColor)
                    .cornerRadius(style.windowCornerRadius)
                    .padding(4)
                    .background(style.windowColor)
                    .cornerRadius(style.windowCornerRadius)
                    .padding(.horizontal, 16)
                    .padding(.bottom, max(controlsVisible ? 128 : 0, style.bottomPlacement))
            }
        }
        .allowsHitTesting(false)
    }

    private var autoHideKey: UInt? {
        guard controlsVisible, !screenLocked, gesture == nil, viewModel.transport.status == .playing,
              scrubPosition == nil, !showQualitySelector, !showAudioSelector, !showSubtitleSelector,
              viewModel.resumeOffer == nil, !showPlaybackSettings, !showEpisodes,
              !voiceOverEnabled, !switchControlEnabled, scenePhase == .active else { return nil }
        return controlInteraction
    }

    private func handleSurfaceEvent(_ event: VideoSurfaceGestures.Event, surface: AVPlayerVideoPlaybackSurface) {
        guard !screenLocked, scenePhase == .active else { return }
        switch event {
        case .tap:
            if controlsVisible {
                setControlsVisible(false)
            } else {
                revealControls()
            }
        case .doubleTap(let side):
            if let target = viewModel.seek(by: side == .left ? -10 : 10) {
                seekFeedback = SeekFeedback(side: side, target: target)
                controlInteraction &+= 1
            }
        case .doubleTapCenter:
            guard hasPresentationSize else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                // Filled or manually zoomed goes back to fit; otherwise fill.
                setFillsVideo(!fillsVideo && videoZoom <= 1)
            }
        case .hold(let held):
            if held {
                if viewModel.setPlaybackBoost(true) { gesture = .boost }
            } else if case .boost = gesture {
                endSurfaceInteraction()
            }
        case .pinchBegan:
            gesture = .pinch(initialZoom: videoZoom, initialFillsVideo: fillsVideo)
        case .pinchChanged(let scale):
            if case .pinch(let initialZoom, _) = gesture {
                applyPinchZoom(initialZoom * scale)
            }
        case .pinchEnded(let cancelled):
            if case .pinch(let initialZoom, let initialFillsVideo) = gesture, cancelled {
                videoZoom = initialZoom
                fillsVideo = initialFillsVideo
            }
            endSurfaceInteraction()
        case .dragBegan(let side, let screen):
            let initial: CGFloat
            if side == .left {
                guard let screen else { return }
                if brightnessAdjustment?.screen !== screen {
                    brightnessAdjustment?.restore()
                    brightnessAdjustment = VideoBrightnessAdjustment(screen: screen)
                }
                initial = screen.brightness
            } else {
                initial = CGFloat(surface.volume)
            }
            gesture = .level(side: side, initial: initial, current: initial)
        case .dragChanged(let change):
            guard case .level(let side, let initial, _) = gesture else { return }
            let level = min(max(initial + change, 0), 1)
            if side == .left {
                brightnessAdjustment?.set(level)
            } else {
                surface.volume = Float(level)
            }
            gesture = .level(side: side, initial: initial, current: level)
        case .dragEnded:
            if case .level = gesture { endSurfaceInteraction() }
        }
    }

    private var hasPresentationSize: Bool {
        videoPresentationSize.width > 0 && videoPresentationSize.height > 0
    }

    /// Zoom that makes the video cover the surface, from the same aspect-fit geometry the render surface uses.
    private var fillZoom: CGFloat {
        Self.fillScale(bounds: surfaceSize, presentation: videoPresentationSize)
    }

    private func applyPinchZoom(_ raw: CGFloat) {
        let clamped = min(max(raw, 1), Self.maxVideoZoom)
        let fill = fillZoom
        guard hasPresentationSize, abs(clamped - fill) < Self.fillSnapTolerance else {
            userChangedZoom(to: clamped)
            return
        }
        if videoZoom != fill { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        videoZoom = fill
        fillsVideo = true
    }

    /// Sets zoom by hand; moving away from fill ends fill mode.
    private func userChangedZoom(to zoom: CGFloat) {
        videoZoom = zoom
        if abs(zoom - fillZoom) > Self.fillSnapTolerance { fillsVideo = false }
    }

    private func setFillsVideo(_ fills: Bool) {
        fillsVideo = fills
        videoZoom = fills ? fillZoom : 1
    }

    /// Keeps a filled picture covering the surface when the surface or video size changes.
    private func refitFilledVideo() { if fillsVideo { videoZoom = fillZoom } }

    private func presentPendingSubtitleAppearance() {
        guard subtitleAppearanceRequested, !showSubtitleSelector else { return }
        subtitleAppearanceRequested = false
        showSubtitleAppearance = true
    }

    private func endSurfaceInteraction(restoreBrightness: Bool = false) {
        if case .boost = gesture { viewModel.setPlaybackBoost(false) }
        if gesture != nil {
            gesture = nil
            controlInteraction &+= 1
        }
        if restoreBrightness {
            brightnessAdjustment?.restore()
            brightnessAdjustment = nil
        }
    }

    @ViewBuilder
    private var gestureFeedback: some View {
        Group {
            if !screenLocked {
                switch gesture {
                case .boost:
                    Label(2.formatted(.number) + "×", systemImage: "forward.fill")
                        .accessibilityIdentifier("videoBoostFeedback")
                case .level(let side, _, let level):
                    Label(Double(level).formatted(.percent.precision(.fractionLength(0))),
                          systemImage: side == .left ? "sun.max.fill" : "speaker.wave.2.fill")
                case .pinch:
                    Text(Double(videoZoom).formatted(.percent.precision(.fractionLength(0))))
                case nil:
                    if let seekFeedback {
                        Label(Self.formattedTime(seekFeedback.target),
                              systemImage: seekFeedback.side == .left ? "gobackward.10" : "goforward.10")
                    }
                }
            }
        }
        .font(.callout.monospacedDigit().weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.black.opacity(0.8), in: Capsule())
        .opacity(!screenLocked && (gesture != nil || seekFeedback != nil) ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var unlockOverlay: some View {
        Button {
            screenLocked = false
            revealControls()
        } label: {
            Label("Unlock Playback Controls", systemImage: "lock.fill")
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.8), in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityIdentifier("videoUnlock")
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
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
                        .ignoresSafeArea(edges: .bottom)
                }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    var closeButton: some View {
        Button(action: close) {
            Label("Close", systemImage: "xmark")
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("videoClose")
    }

    @ViewBuilder
    private var navigationControls: some View {
        closeButton
        Spacer(minLength: 0)
        if viewModel.episodeCatalog.episodes.count > 1 {
            Button {
                revealControls()
                showEpisodes = true
            } label: {
                Label("Episodes", systemImage: "list.bullet")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("videoEpisodes")
        }
    }

    private func toolbar(video: Anime.Video) -> some View {
        HStack(spacing: 4) {
            navigationControls
            Button {
                revealControls()
                showPlaybackSettings = true
            } label: {
                Label("Playback Settings", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("videoPlaybackSettings")
            if viewModel.pictureInPictureState.isSupported {
                pictureInPictureButton
            }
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
                    .contentShape(Rectangle())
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
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("videoSubtitles")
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
                        .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    private var pictureInPictureButton: some View {
        let state = viewModel.pictureInPictureState
        return Button {
            revealControls()
            viewModel.startPictureInPicture()
        } label: {
            Label(
                String(localized: "Picture in Picture", comment: "Toolbar button that moves the playing video into a Picture in Picture window"),
                systemImage: "pip.enter"
            )
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .disabled(state.isTransitioning || !state.isPossible || state.subtitlesUnavailable)
        .accessibilityIdentifier("videoPictureInPicture")
        .accessibilityHint(state.subtitlesUnavailable
            ? Text("Subtitles can't be shown in Picture in Picture for this video.", comment: "VoiceOver hint on the disabled Picture in Picture button when the video's subtitles can't be drawn in Picture in Picture")
            : Text(verbatim: ""))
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
                if let next = viewModel.nextEpisodeIndex {
                    Button {
                        viewModel.selectEpisode(at: next)
                    } label: {
                        Label("Next Episode", systemImage: "forward.end")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("videoNextEpisode")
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
        VideoTimelineSlider(
            position: viewModel.transport.position,
            range: range,
            onBegan: { position in
                scrubPosition = position
                revealControls()
            },
            onChanged: { scrubPosition = $0 },
            onEnded: { position in
                scrubPosition = nil
                viewModel.seek(to: position)
                revealControls()
            },
            onCancelled: {
                scrubPosition = nil
                revealControls()
            }
        )
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            if let position = scrubPosition {
                VStack(spacing: 4) {
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 200, maxHeight: 112)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    Text(Self.formattedTime(position))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                .offset(y: -32)
                .allowsHitTesting(false)
            }
        }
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

    private struct ThumbnailRequest: Equatable {
        let generation: UInt64
        let time: Double
    }

    private var thumbnailRequest: ThumbnailRequest? {
        guard scenePhase == .active, let position = scrubPosition, position.isFinite else { return nil }
        return ThumbnailRequest(generation: viewModel.transport.itemGeneration, time: floor(position * 2) / 2)
    }

    private func persistSubtitleAppearance() {
        guard subtitleAppearanceDirty else { return }
        viewModel.saveSubtitleAppearance(subtitleAppearanceValue.rawValue)
    }

    private func refreshSubtitleStyle() {
        let style = VideoSubtitleStyle.current()
        subtitleStyle = style
        resolvedSubtitleStyle = style.applying(subtitleAppearanceValue)
    }

    private var playbackSettings: some View {
        NavigationView {
            Form {
                Section {
                    Toggle("Fill Video", isOn: Binding(get: { fillsVideo }, set: { setFillsVideo($0) }))
                    Slider(value: Binding(get: { videoZoom }, set: { userChangedZoom(to: $0) }), in: 1...Self.maxVideoZoom) {
                        Text("Video Zoom")
                    }
                    .accessibilityValue(Text(Double(videoZoom).formatted(.percent)))
                    .accessibilityIdentifier("videoZoom")
                    if let surface = viewModel.playbackSurface as? AVPlayerVideoPlaybackSurface {
                        Slider(value: Binding(
                            get: { Double(surface.volume) },
                            set: {
                                surface.volume = Float($0)
                                controlInteraction &+= 1
                            }
                        ), in: 0...1) {
                            Text("Playback Volume")
                        }
                        .accessibilityValue(Text(Double(surface.volume).formatted(.percent)))
                        .accessibilityIdentifier("videoVolume")
                    }
                    if let screen = sceneGeometry.screen {
                        Slider(value: Binding(
                            get: { screen.brightness },
                            set: { level in
                                if brightnessAdjustment?.screen !== screen {
                                    brightnessAdjustment?.restore()
                                    brightnessAdjustment = VideoBrightnessAdjustment(screen: screen)
                                }
                                brightnessAdjustment?.set(level)
                                controlInteraction &+= 1
                            }
                        ), in: 0...1) {
                            Text("Brightness")
                        }
                        .accessibilityValue(Text(Double(screen.brightness).formatted(.percent)))
                        .accessibilityIdentifier("videoBrightness")
                    }
                    Button {
                        if landscapeRequested {
                            sceneGeometry.exitFullscreen { outcome in
                                switch outcome {
                                case .requested: landscapeRequested = false
                                case .denied:
                                    landscapeRequested = true
                                    rotationUnavailable = true
                                case .unavailable:
                                    landscapeRequested = false
                                    rotationUnavailable = true
                                }
                            }
                        } else {
                            sceneGeometry.enterFullscreen { outcome in
                                switch outcome {
                                case .requested: landscapeRequested = true
                                case .denied, .unavailable:
                                    landscapeRequested = false
                                    rotationUnavailable = true
                                }
                            }
                        }
                    } label: {
                        if landscapeRequested {
                            Label("Restore Orientation", systemImage: "arrow.down.right.and.arrow.up.left")
                        } else {
                            Label("Rotate to Landscape", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    .accessibilityIdentifier("videoRotate")
                    Button {
                        endSurfaceInteraction()
                        seekFeedback = nil
                        screenLocked = true
                        setControlsVisible(false)
                        showPlaybackSettings = false
                    } label: {
                        Label("Lock Playback Controls", systemImage: "lock.open")
                    }
                    .accessibilityIdentifier("videoLock")
                } header: {
                    Text("Playback")
                } footer: {
                    Text("Double-tap the left or right side to seek 10 seconds, or the middle to fill or fit the screen. Swipe up or down on the left for brightness and on the right for playback volume. Hold to play at twice the speed. Pinch to zoom.")
                }
                if rotationUnavailable {
                    Text("Rotate your device to change the video orientation. The current window may not allow rotation.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    NavigationLink {
                        VideoSubtitleAppearanceView(appearance: subtitleAppearance)
                    } label: {
                        Text("Subtitle Appearance")
                    }
                } footer: {
                    Text("Appearance changes apply to separate subtitle tracks. Subtitles burned into the video cannot be changed.")
                }
            }
            .navigationTitle("Playback Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showPlaybackSettings = false }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var subtitleAppearanceSheet: some View {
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

    private var episodeSelector: some View {
        NavigationView {
            List(viewModel.episodeCatalog.episodes.indices, id: \.self) { index in
                let episode = viewModel.episodeCatalog.episodes[index]
                Button {
                    viewModel.selectEpisode(at: index)
                    showEpisodes = false
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            if let title = episode.title, !title.isEmpty {
                                Text(title)
                            } else if let number = episode.episode, number.isFinite {
                                Text("Episode \(number.formatted())")
                            } else {
                                Text(episode.key)
                            }
                            if let language = episode.lang { Text(language).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if episode.isPaywalled {
                            Image(systemName: "lock.fill")
                        } else if index == viewModel.selectedEpisodeIndex {
                            Image(systemName: "checkmark")
                        }
                    }
                    .frame(minHeight: 44)
                }
                .disabled(episode.isPaywalled)
                .accessibilityIdentifier("videoEpisode-\(index)")
            }
            .navigationTitle("Episodes")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showEpisodes = false }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func close() {
        endSurfaceInteraction(restoreBrightness: true)
        viewModel.playbackCoordinator.cancelThumbnail()
        viewModel.close()
        dismiss()
    }
}
