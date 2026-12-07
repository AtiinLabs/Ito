import Foundation
import ito_runner

nonisolated enum PluginManagementServerLink {
    static func resolve(_ relativePath: String, against baseURL: URL) throws -> URL {
        guard relativePath.utf8.count <= 2048, !relativePath.hasPrefix("/"),
              relativePath.utf8.allSatisfy({ byte in
                  switch byte {
                  case 45...47, 48...57, 65...90, 95, 97...122, 126: true
                  default: false
                  }
              }) else { throw PluginManagementFailure.invalidRequest }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              components.host != nil, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { throw PluginManagementFailure.invalidRequest }
        let path = components.percentEncodedPath
        let directory = path.hasSuffix("/") ? path : path + "/"
        if !relativePath.isEmpty {
            let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
            let segments = relativePath.hasSuffix("/") ? parts.dropLast() : parts[...]
            guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw PluginManagementFailure.invalidRequest
            }
        }
        components.percentEncodedPath = directory + relativePath
        guard let result = components.url else { throw PluginManagementFailure.invalidRequest }
        return result
    }
}

nonisolated struct PluginManagementBrowserTarget: Sendable {
    let approvedBaseURL: URL
    var requiresInsecureTransportConfirmation: Bool { approvedBaseURL.scheme == "http" }
    fileprivate let relativePath: String
    fileprivate let url: URL
    fileprivate let binding: PluginOriginBinding
    fileprivate let use: OriginUse
}

nonisolated struct PluginManagementServerLinkResolver: Sendable {
    let authority: PluginSiteAuthority

    func target(pluginID: String, relativePath: String, use: OriginUse = .pages) throws -> PluginManagementBrowserTarget {
        guard use == .pages || use == .actions else { throw PluginManagementFailure.invalidRequest }
        let binding = try authority.captureBinding(pluginID: pluginID, use: use)
        let base = try authority.approvedBaseURL(for: binding)
        let url = try PluginManagementServerLink.resolve(relativePath, against: base)
        guard authority.allowsServerURL(url, binding: binding) else { throw PluginManagementFailure.staleBinding }
        return PluginManagementBrowserTarget(approvedBaseURL: base, relativePath: relativePath, url: url, binding: binding, use: use)
    }

    func revalidateBeforeDispatch(_ target: PluginManagementBrowserTarget) throws -> URL {
        let checked = try self.target(pluginID: target.binding.pluginID, relativePath: target.relativePath, use: target.use)
        guard checked.binding == target.binding, checked.approvedBaseURL == target.approvedBaseURL,
              checked.url == target.url else { throw PluginManagementFailure.staleBinding }
        return checked.url
    }
}
