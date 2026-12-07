import Foundation

/// Builds the `ito://<plugin_id>/<locator>` request the existing plugin image pipeline resolves through
/// the plugin's own `get_image_request`. Management page locators are plugin-relative: absolute URLs,
/// other schemes and anything the pipeline's parser wouldn't read back identically are rejected, so a
/// plugin can't point the app at an arbitrary host.
nonisolated enum PluginManagementImageLocator {
    static let maximumLength = 2_048

    static func url(pluginID: String, locator: String) -> URL? {
        guard !pluginID.isEmpty, !locator.isEmpty, locator.utf8.count <= maximumLength,
              !locator.hasPrefix("/"), !locator.hasPrefix("\\"),
              !locator.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) }),
              !hasScheme(locator) else { return nil }
        var components = URLComponents()
        components.scheme = "ito"
        components.host = pluginID
        if let question = locator.firstIndex(of: "?") {
            components.path = "/" + locator[..<question]
            components.query = String(locator[locator.index(after: question)...])
        } else {
            components.path = "/" + locator
        }
        guard let url = components.url,
              let parsed = try? PluginImageLocator.parse(url),
              parsed.pluginID == pluginID, parsed.realURLString == locator else { return nil }
        return url
    }

    /// `scheme:` before any path or query separator marks an absolute URL.
    private static func hasScheme(_ locator: String) -> Bool {
        guard let colon = locator.firstIndex(of: ":") else { return false }
        let head = locator[..<colon]
        return !head.contains("/") && !head.contains("?")
    }
}
