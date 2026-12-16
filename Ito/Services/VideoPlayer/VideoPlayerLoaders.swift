import Foundation
import ito_runner

@MainActor
protocol VideoStreamLoading: AnyObject {
    func videos(for anime: Anime, episode: Anime.Episode, operation: PluginNetworkOperation) async throws -> [Anime.Video]
}

@MainActor
final class ItoRunnerVideoStreamLoader: VideoStreamLoading {
    let runner: ItoRunner
    private let pluginID: String
    private let contexts: PluginNetworkContexts

    init(runner: ItoRunner, pluginID: String, contexts: PluginNetworkContexts) {
        self.runner = runner
        self.pluginID = pluginID
        self.contexts = contexts
    }

    func videos(for anime: Anime, episode: Anime.Episode, operation: PluginNetworkOperation) async throws -> [Anime.Video] {
        let context = contexts.context(pluginID: pluginID, operation)
        return try await pluginCall {
            try await runner.getEpisodeVideos(anime: anime, episode: episode, context: context)
        }
    }
}

@MainActor
protocol VideoSubtitleTextLoading: AnyObject {
    func data(from urlString: String, authority: NetworkRequestAuthority?) async throws -> Data
    func text(from urlString: String, authority: NetworkRequestAuthority?) async throws -> String
}

extension VideoSubtitleTextLoading {
    func text(from urlString: String) async throws -> String {
        try await text(from: urlString, authority: nil)
    }
}

enum VideoSubtitleLoaderError: Error {
    case invalidURL
    case nonUTF8Data
}

@MainActor
final class URLSessionVideoSubtitleLoader: VideoSubtitleTextLoading {
    private let session: URLSession
    /// Where the subtitle download gets its authority. A subtitle is part of what the viewer asked to watch, so it
    /// is foreground reading; without a provider (tests) the request is not gated.
    private let authorities: AppNetworkAuthorityProvider?

    init(session: URLSession = URLSession(configuration: .default), authorities: AppNetworkAuthorityProvider? = nil) {
        self.session = session
        self.authorities = authorities
    }

    func data(from urlString: String, authority: NetworkRequestAuthority?) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw VideoSubtitleLoaderError.invalidURL
        }
        let transport = PolicyHTTPTransport(session: session, authority: authority ?? authorities?.authority(purpose: .foregroundReading))
        let (data, _) = try await transport.data(for: URLRequest(url: url))
        return data
    }

    func text(from urlString: String, authority: NetworkRequestAuthority?) async throws -> String {
        let data = try await data(from: urlString, authority: authority)
        guard let text = String(data: data, encoding: .utf8) else {
            throw VideoSubtitleLoaderError.nonUTF8Data
        }
        return text
    }
}
