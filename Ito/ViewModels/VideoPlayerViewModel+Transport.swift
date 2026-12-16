import Foundation

extension VideoPlayerViewModel {
    func togglePlayback() {
        guard isActive, playbackSurface != nil else { return }
        if transport.wantsPlayback {
            playbackCoordinator.pause()
        } else {
            playbackCoordinator.play()
        }
    }

    func seek(to position: Double) {
        guard isActive, playbackSurface != nil else { return }
        playbackCoordinator.seek(to: position)
    }

    func seek(by offset: Double) -> Double? {
        guard isActive, playbackSurface != nil else { return nil }
        return playbackCoordinator.seek(by: offset)
    }

    @discardableResult
    func setPlaybackBoost(_ active: Bool) -> Bool {
        guard isActive, playbackSurface != nil else { return false }
        return playbackCoordinator.setPlaybackBoost(active)
    }

    func saveSubtitleAppearance(_ rawValue: String) {
        let preceding = subtitlePreferencesSaveTask
        let save = dependencies.saveSubtitleAppearance
        let operationID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.finishTestingOperation(operationID) }
            await preceding?.value
            do {
                try await save(rawValue)
            } catch {
                if let self, self.isActive { self.subtitleAppearanceSaveFailed = true }
            }
        }
        subtitlePreferencesSaveTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    var activeSkipSegment: AniSkipSegment? {
        guard let range = transport.seekableRange else { return nil }
        return skipSegments.first { transport.position >= $0.start && transport.position < $0.end && range.contains($0.end) }
    }

    func skip(_ segment: AniSkipSegment) {
        guard activeSkipSegment == segment else { return }
        seek(to: segment.end)
    }
}
