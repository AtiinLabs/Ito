import Foundation
import ito_runner

extension VideoPlayerViewModel {
    // MARK: - Subtitle loading and playback-time effects

    func beginSubtitleLoad(_ subtitle: Anime.Subtitle) {
        let loader = dependencies.subtitleLoader
        let authority = streamAuthority
        startSubtitleLoad(token: VideoSubtitleToken(subtitle)) {
            let data = try await loader.data(from: subtitle.url, authority: authority)
            let fileName = URL(string: subtitle.url)?.lastPathComponent
            return try await Task.detached(priority: .userInitiated) {
                try SubtitleDecoder.decode(
                    data,
                    fileName: fileName,
                    language: nil,
                    formatHint: nil
                ).vttCues
            }.value
        }
    }

    /// Loads a subtitle the finder already fetched and decoded; its text is in memory, so no network call.
    func beginFoundSubtitleLoad(_ found: FoundSubtitle) {
        startSubtitleLoad(token: VideoSubtitleToken(found)) {
            try await Task.detached(priority: .userInitiated) {
                try SubtitleDecoder.decode(
                    Data(found.text.utf8),
                    fileName: nil,
                    language: nil,
                    formatHint: nil
                ).vttCues
            }.value
        }
    }

    private func startSubtitleLoad(
        token: VideoSubtitleToken,
        load: @escaping @MainActor () async throws -> [VTTCue]
    ) {
        guard isActive else { return }
        if subtitleOperationID != nil, activeSubtitleToken == token { return }

        cancelSubtitleLoad(outcome: .cancelled)
        let operationID = UUID()
        let session = sessionID
        activeSubtitleToken = token
        subtitleOperationID = operationID
        logStarted(kind: .subtitleLoad, operationID: operationID)

        let task = Task { @MainActor [weak self] in
            defer { self?.finishTestingOperation(operationID) }
            do {
                let cues = try await load()
                self?.completeSubtitleLoad(
                    cues,
                    token: token,
                    operationID: operationID,
                    session: session
                )
            } catch {
                self?.failSubtitleLoad(
                    error,
                    token: token,
                    operationID: operationID,
                    session: session
                )
            }
        }
        subtitleTask = task
        retainTestingOperation(task, operationID: operationID)
    }

    private func completeSubtitleLoad(
        _ cues: [VTTCue],
        token: VideoSubtitleToken,
        operationID: UUID,
        session: UUID
    ) {
        guard isCurrentSubtitleLoad(
            token: token,
            operationID: operationID,
            session: session
        ) else {
            logFinishedOnce(
                kind: .subtitleLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        subtitleTask = nil
        subtitleOperationID = nil
        activeSubtitleToken = nil
        parsedSubtitles = cues
        subtitleIndex = VTTCueIndex(cues: cues)
        publishSubtitleBurnIn()
        updateSubtitle(at: transport.position)
        logFinishedOnce(kind: .subtitleLoad, operationID: operationID, outcome: .succeeded)
    }

    private func failSubtitleLoad(
        _ error: any Error,
        token: VideoSubtitleToken,
        operationID: UUID,
        session: UUID
    ) {
        guard isCurrentSubtitleLoad(
            token: token,
            operationID: operationID,
            session: session
        ) else {
            logFinishedOnce(
                kind: .subtitleLoad,
                operationID: operationID,
                outcome: .ignoredStale
            )
            return
        }
        subtitleTask = nil
        subtitleOperationID = nil
        activeSubtitleToken = nil
        let outcome: PresentationEventOutcome
        if error is CancellationError {
            outcome = .cancelled
        } else if error is VideoSubtitleTrackError {
            outcome = .failed(.unknown)
        } else {
            outcome = .failed(.network)
        }
        logFinishedOnce(kind: .subtitleLoad, operationID: operationID, outcome: outcome)
    }

    private var selectedSubtitleToken: VideoSubtitleToken? {
        switch selectedSubtitleTrack {
        case let .source(subtitle):
            return VideoSubtitleToken(subtitle)
        case let .found(found):
            return VideoSubtitleToken(found)
        case nil:
            return nil
        }
    }

    private func isCurrentSubtitleLoad(
        token: VideoSubtitleToken,
        operationID: UUID,
        session: UUID
    ) -> Bool {
        isActive
            && sessionID == session
            && subtitleOperationID == operationID
            && activeSubtitleToken == token
            && selectedSubtitleToken == token
            && !Task.isCancelled
    }

    func cancelSubtitleLoad(outcome: PresentationEventOutcome) {
        if let operationID = subtitleOperationID {
            logFinishedOnce(kind: .subtitleLoad, operationID: operationID, outcome: outcome)
        }
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleOperationID = nil
        activeSubtitleToken = nil
    }

    func updateSubtitle(at currentTime: Double) {
        let next = subtitleIndex?.activeCues(at: currentTime - subtitleDelay) ?? []
        if currentSubtitleCues != next {
            currentSubtitleCues = next
        }
    }

    static func removingPlaceholderSubtitles(_ video: Anime.Video) -> Anime.Video {
        var video = video
        video.subtitles = video.subtitles?.filter { !isPlaceholderSubtitle($0) }
        return video
    }

    /// Source entries that carry no cues: empty URLs, "Off" labels, and header-only data URLs.
    private static func isPlaceholderSubtitle(_ subtitle: Anime.Subtitle) -> Bool {
        let url = subtitle.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty { return true }
        if subtitle.language.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Off") == .orderedSame {
            return true
        }
        return isHeaderOnlyDataURL(url)
    }

    private static func isHeaderOnlyDataURL(_ url: String) -> Bool {
        guard url.lowercased().hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return false }
        let metadata = url[url.index(url.startIndex, offsetBy: 5)..<comma].lowercased()
        let body = String(url[url.index(after: comma)...])
        let decoded = metadata.hasSuffix(";base64")
            ? Data(base64Encoded: body).flatMap { String(data: $0, encoding: .utf8) }
            : body.removingPercentEncoding
        guard let decoded else { return false }
        return !decoded.contains("-->")
    }
}

private enum VideoSubtitleTrackError: Error {
    case noCues
}

enum VideoSubtitleToken: Equatable {
    case source(url: String, language: String, format: String, isHardsub: Bool)
    case found(provider: SubtitleProviderID, value: String)

    init(_ subtitle: Anime.Subtitle) {
        self = .source(
            url: subtitle.url,
            language: subtitle.language,
            format: subtitle.format,
            isHardsub: subtitle.isHardsub
        )
    }

    init(_ found: FoundSubtitle) {
        self = .found(provider: found.candidate.id.provider, value: found.candidate.id.value)
    }
}
