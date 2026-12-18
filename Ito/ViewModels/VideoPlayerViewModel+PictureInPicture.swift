import Foundation

extension VideoPlayerViewModel {
    /// The player view went away. While PiP carries the video the model stays alive under the
    /// handoff host; otherwise it closes.
    func presentationDidEnd() {
        presentationAttached = false
        if pictureInPictureState.isActive || pictureInPictureState.isTransitioning {
            dependencies.pictureInPictureHost?.adopt(self)
        } else {
            disappear()
        }
    }

    func startPictureInPicture() {
        guard isActive, playbackSurface != nil else { return }
        playbackCoordinator.startPictureInPicture()
    }

    func stopPictureInPicture() {
        playbackCoordinator.stopPictureInPicture()
    }

    /// Applies the subtitle appearance to burned-in cues shown in PiP.
    func setSubtitleBurnInStyle(_ style: VideoSubtitleStyle) {
        subtitleBurnInStyle = style
        publishSubtitleBurnIn()
    }

    func publishSubtitleBurnIn() {
        guard let subtitleBurnInStyle else { return }
        playbackCoordinator.setSubtitleBurnIn(cues: parsedSubtitles, style: subtitleBurnInStyle)
    }

    func pictureInPictureDidUpdate(_ state: VideoPictureInPictureState) {
        pictureInPictureState = state
        if state.isActive {
            pictureInPictureWasActive = true
        }
        let engaged = state.isActive || state.isTransitioning
        guard !engaged else { return }
        // A failed start also leaves the transitioning state, but PiP never became active, so it is not a stop.
        let stopped = pictureInPictureWasActive
        pictureInPictureWasActive = false
        guard stopped else { return }
        let restored = pictureInPictureRestored
        pictureInPictureRestored = false
        guard isActive, !restored else { return }
        if presentationAttached {
            playbackCoordinator.pause()
        } else {
            dependencies.pictureInPictureHost?.end()
        }
    }

    func restoreFromPictureInPicture(completion: @escaping @MainActor (Bool) -> Void) {
        let finish: (Bool) -> Void = { [weak self] restored in
            self?.pictureInPictureRestored = restored
            completion(restored)
        }
        guard isActive else {
            finish(false)
            return
        }
        if presentationAttached {
            finish(true)
        } else if let host = dependencies.pictureInPictureHost {
            host.presentRestored(self, completion: finish)
        } else {
            finish(false)
        }
    }
}
