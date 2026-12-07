import Foundation
import ito_runner

nonisolated enum PluginOriginError: Error, Equatable, Sendable {
    case invalidDeclaration, invalidURL, insecureTransport, consentRequired, staleBinding, cleanupPending
}

/// Server identity includes the case-sensitive base path. Never contains query, fragment or user information.
nonisolated struct PluginServerBase: Hashable, Sendable {
    let scheme: String
    let host: String
    let effectivePort: Int
    let path: String

    var origin: String {
        let authority = host.contains(":") ? "[\(host)]" : host
        let port = effectivePort == (scheme == "https" ? 443 : 80) ? "" : ":\(effectivePort)"
        return "\(scheme)://\(authority)\(port)"
    }
    var identity: String { origin + path }
    var url: URL { URL(string: identity + "/")! }
    var permitsHTTP: Bool { scheme == "http" && LocalNetworkClassifier.permitsInsecureHTTP(host: host) }

    static func normalize(_ input: String) throws -> Self {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.allSatisfy({ $0 > 32 && $0 != 127 }), !value.contains("\\"),
              let c = URLComponents(string: value), let scheme = c.scheme?.lowercased(),
              scheme == "https" || scheme == "http", c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, let rawHost = c.host,
              let host = LocalNetworkClassifier.canonicalHost(rawHost),
              c.port.map({ (1...65535).contains($0) }) ?? true else { throw PluginOriginError.invalidURL }
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        guard path.isEmpty || path.hasPrefix("/"), validPath(path) else { throw PluginOriginError.invalidURL }
        return Self(scheme: scheme, host: host, effectivePort: c.port ?? (scheme == "https" ? 443 : 80), path: path)
    }

    /// Queries may be accepted by the transport, but never as part of the server's identity.
    func contains(_ url: URL, allowQuery: Bool = false) -> Bool {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.fragment == nil,
              allowQuery || c.query == nil else { return false }
        c.query = nil
        guard let text = c.string, let other = try? Self.normalize(text),
              other.origin == origin else { return false }
        return path.isEmpty || other.path == path || other.path.hasPrefix(path + "/")
    }

    private static func validPath(_ path: String) -> Bool {
        // Reject encoded dot/separator/percent forms rather than trying to agree with every server's decoder.
        let lower = path.lowercased()
        guard !["%2e", "%2f", "%5c", "%25", "%00"].contains(where: lower.contains), !path.contains("//") else { return false }
        return path.split(separator: "/").allSatisfy { $0 != "." && $0 != ".." }
    }
}

/// Where a privileged plugin's server comes from. Static manifest metadata never moves the installed URL.
nonisolated enum PluginOriginBase: Sendable, Equatable {
    /// Dynamic: the user's URL setting is the server; `defaultURL` is the plugin's declared fallback.
    case setting(id: String, defaultURL: String)
    /// Static: the installed bundle URL, normalized.
    case manifest(PluginServerBase)
}

nonisolated enum PluginAccountControls: Sendable, Equatable {
    /// Only these explicit setting edits rotate the account generation.
    case declared(Set<String>)
    /// Manifest metadata without account declarations: every explicit setting edit rotates the account generation.
    case allExplicit
}

/// Normalized authority declaration for a privileged plugin (dynamic or static). Feature-zero plugins never reach this type.
nonisolated struct PluginSiteDeclaration: Sendable, Equatable {
    /// Any of these bits moves the plugin out of legacy manifest browsing and into scoped consent.
    static let privilegedFeatures: PluginFeatures = [.syncPush, .syncPull, .actions, .pages, .userOrigin]
    private static let alwaysSupported: Set<OriginUse> = [.images, .linkHandling, .signIn]

    let generation = UUID()
    let base: PluginOriginBase
    let label: String?
    let allowsPrivateHTTP: Bool
    let uses: Set<OriginUse>
    let accountControls: PluginAccountControls
    let accountLabelSettingID: String?

    /// `wire == nil` means the export is absent. Dynamic declarations fail closed on absence; static declarations take the restrictive default.
    init(wire: SiteDeclaration?, features: PluginFeatures, installedURL: String?, surface: SettingsSurface?) throws {
        let advertised = Self.advertisedUses(features)
        let supported = advertised.union(Self.alwaysSupported)
        if features.contains(.userOrigin) {
            guard let wire, wire.v == 1, wire.manifestOrigin == nil, let origin = wire.userOrigin,
                  origin.http != .unknown, !origin.uses.contains(.unknown), Set(origin.uses).count == origin.uses.count,
                  Set(origin.uses).isSubset(of: supported) else { throw PluginOriginError.invalidDeclaration }
            let controls = Self.controls(surface)
            guard let matches = controls[origin.settingId], matches.count == 1,
                  case .text(let text) = matches[0].kind, text.flags == [.url] else { throw PluginOriginError.invalidDeclaration }
            try Self.validateAccountControls(origin.accountSettingIds, label: origin.accountLabelSettingId,
                                             exclude: origin.settingId, controls: controls)
            base = .setting(id: origin.settingId, defaultURL: text.defaultValue)
            label = origin.label
            allowsPrivateHTTP = origin.http == .privateNetworkOnly
            uses = Set(origin.uses)
            accountControls = .declared(Set(origin.accountSettingIds))
            accountLabelSettingID = origin.accountLabelSettingId
        } else {
            guard let installedURL, let manifestBase = try? PluginServerBase.normalize(installedURL) else {
                throw PluginOriginError.invalidDeclaration
            }
            if let wire, wire.v != 1 || wire.userOrigin != nil { throw PluginOriginError.invalidDeclaration }
            base = .manifest(manifestBase)
            if let origin = wire?.manifestOrigin {
                guard origin.http != .unknown, !origin.uses.contains(.unknown),
                      Set(origin.uses).count == origin.uses.count else { throw PluginOriginError.invalidDeclaration }
                try Self.validateAccountControls(origin.accountSettingIds, label: origin.accountLabelSettingId,
                                                 exclude: nil, controls: Self.controls(surface))
                // Manifest metadata may narrow the binary's advertised uses, never widen them.
                uses = Set(origin.uses).intersection(supported)
                allowsPrivateHTTP = origin.http == .privateNetworkOnly
                label = origin.label
                accountControls = .declared(Set(origin.accountSettingIds))
                accountLabelSettingID = origin.accountLabelSettingId
            } else {
                uses = advertised
                allowsPrivateHTTP = false
                label = nil
                accountControls = .allExplicit
                accountLabelSettingID = nil
            }
        }
    }

    var settingID: String? {
        if case .setting(let id, _) = base { return id }
        return nil
    }

    var accountSettingIDs: Set<String> {
        if case .declared(let ids) = accountControls { return ids }
        return []
    }

    var usesMask: Int { uses.reduce(0) { $0 | Self.bit($1) } }

    /// Stored shape for the installation-local declaration row. Changing it is an identity change.
    var storedBaseKind: String {
        switch base {
        case .setting: return "setting"
        case .manifest: return "manifest"
        }
    }

    var storedDefaultURL: String {
        switch base {
        case .setting(_, let defaultURL): return (try? PluginServerBase.normalize(defaultURL).identity) ?? ""
        case .manifest(let server): return server.identity
        }
    }

    var storedPolicy: String {
        switch accountControls {
        case .declared: return "declared"
        case .allExplicit: return "all_explicit"
        }
    }

    static func bit(_ use: OriginUse) -> Int {
        switch use {
        case .sync: return 1
        case .pages: return 2
        case .actions: return 4
        case .images: return 8
        case .linkHandling: return 16
        case .signIn: return 32
        case .unknown: return 0
        }
    }

    /// Only the binary's advertised privileged features may produce default or narrowed uses.
    static func advertisedUses(_ features: PluginFeatures) -> Set<OriginUse> {
        var uses: Set<OriginUse> = []
        if features.contains(.syncPush) || features.contains(.syncPull) { uses.insert(.sync) }
        if features.contains(.actions) { uses.insert(.actions) }
        if features.contains(.pages) { uses.insert(.pages) }
        return uses
    }

    private static func controls(_ surface: SettingsSurface?) -> [String: [Control]] {
        guard case .form(let form)? = surface else { return [:] }
        return Dictionary(grouping: form.controls, by: \.id)
    }

    private static func validateAccountControls(_ ids: [String], label: String?, exclude: String?,
                                                controls: [String: [Control]]) throws {
        guard ids.count <= 8, Set(ids).count == ids.count else { throw PluginOriginError.invalidDeclaration }
        for id in ids {
            guard id != exclude, let matches = controls[id], matches.count == 1 else { throw PluginOriginError.invalidDeclaration }
            switch matches[0].kind {
            case .toggle, .text, .secret, .select: break
            default: throw PluginOriginError.invalidDeclaration
            }
        }
        if let label {
            guard let matches = controls[label], matches.count == 1, case .text(let text) = matches[0].kind,
                  text.flags.isEmpty else { throw PluginOriginError.invalidDeclaration }
        }
    }
}

/// Read-only consent state for the sync-origin UI. Never carries credentials or raw setting values.
nonisolated enum PluginOriginConnectionStatus: Sendable, Equatable {
    case neverConnected
    case revoked
    case identityChanged(previous: PluginServerBase)
    case pendingConsent
    case consented
}

extension PluginFeatures {
    /// Privileged bits move discovery and authority off legacy manifest browsing, for dynamic and static plugins alike.
    nonisolated var requiresSiteAuthority: Bool { !isDisjoint(with: PluginSiteDeclaration.privilegedFeatures) }
}

nonisolated struct PluginOriginBinding: Hashable, Sendable {
    let pluginID: String
    let scope: PluginServerScope
    let base: PluginServerBase
    /// Consent changes invalidate captured operations even when the server/account stay the same.
    let consentRevision: String?
    var declarationGeneration: UUID = UUID()
}

nonisolated struct PluginOriginConsentRequest: Sendable, Equatable {
    let binding: PluginOriginBinding
    let label: String?
    let accountLabel: String?
    let uses: Set<OriginUse>
    var requiresInsecureAcknowledgment: Bool { binding.base.scheme == "http" }
}

nonisolated struct PluginDeclaredSites: Sendable {
    let origins: Set<String>
    let insecureLocal: String?
    static let none = Self(origins: [], insecureLocal: nil)
}

/// A live, host-owned partition resolver. Requests/guest headers can never create a declaration.
nonisolated struct PluginSiteScope: Sendable, ExpressibleByArrayLiteral {
    private let resolve: @Sendable () -> Set<String>
    private let readiness: @Sendable () -> Bool
    init(transportReady: @escaping @Sendable () -> Bool = { true },
         resolve: @escaping @Sendable () -> Set<String>) {
        self.readiness = transportReady
        self.resolve = resolve
    }
    init(arrayLiteral elements: String...) { self = .fixed(Set(elements)) }
    static func fixed(_ sites: Set<String>) -> Self { Self { sites } }
    static func manifest(_ website: String?) -> Self { .fixed(AppNetModule.siteOrigins(declaredBy: website)) }
    var origins: Set<String> { resolve() }
    /// Pending old-account cookie/pin cleanup fences transport, not general Connect consent.
    var transportReady: Bool { readiness() }
    func contains(_ origin: String) -> Bool { origins.contains(origin) }
    var isEmpty: Bool { origins.isEmpty }
}
