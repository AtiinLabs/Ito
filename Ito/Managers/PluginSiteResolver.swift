import Foundation
import ito_runner

/// One live resolver for every runner built by the manager, including ones created before consent.
nonisolated final class PluginSiteResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var plugins: [String: InstalledPlugin] = [:]
    private var authority: PluginSiteAuthority?

    func update(plugins: [String: InstalledPlugin], authority: PluginSiteAuthority?) {
        lock.withLock { self.plugins = plugins; self.authority = authority }
    }
    func scope(for pluginID: String) -> PluginSiteScope {
        PluginSiteScope(transportReady: { [weak self] in
            guard let self else { return false }
            let (plugin, authority) = self.lock.withLock { (self.plugins[pluginID], self.authority) }
            guard let plugin else { return false }
            guard plugin.features.requiresSiteAuthority else { return true }
            let ready = authority?.transportReady(pluginID: pluginID)
            // Static manifest origins browse without consent; only dynamic user origins fail closed without authority.
            return plugin.features.contains(.userOrigin) ? ready == true : ready ?? true
        }) { [weak self] in
            guard let self else { return [] }
            let (plugin, authority) = self.lock.withLock { (self.plugins[pluginID], self.authority) }
            guard let plugin else { return [] }
            if let authority { return authority.declaredSites(pluginID: pluginID).origins }
            // Dynamic user origins are binary authority: a documentation URL is never a fallback.
            guard !plugin.features.contains(.userOrigin) else { return [] }
            return AppNetModule.siteOrigins(declaredBy: plugin.info.url)
        }
    }

    func imageBinding(for pluginID: String) throws -> PluginImageSiteBinding? {
        let (plugin, authority) = lock.withLock { (plugins[pluginID], self.authority) }
        guard let plugin, plugin.features.contains(.userOrigin) else { return nil }
        guard let authority else { throw PluginOriginError.consentRequired }
        return PluginImageSiteBinding(authority: authority, binding: try authority.captureBinding(pluginID: pluginID, use: .images))
    }
}

nonisolated struct PluginImageSiteBinding: Sendable {
    let authority: PluginSiteAuthority
    let binding: PluginOriginBinding
    var origin: String { binding.base.origin }
    func check() throws { try authority.checkBinding(binding) }
    func permits(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.user == nil, c.password == nil,
              c.fragment == nil, let host = c.host, let canonicalHost = LocalNetworkClassifier.canonicalHost(host),
              c.scheme?.lowercased() == binding.base.scheme else { return false }
        return canonicalHost == binding.base.host
            && (c.port ?? (binding.base.scheme == "https" ? 443 : 80)) == binding.base.effectivePort
    }
}
