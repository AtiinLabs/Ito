import Foundation
import WebKit

/// Which cookie domains belong to a source's website. A cookie belongs to the site's host, a subdomain of it, or a
/// parent domain of it that is not a public suffix (as `www.` sites set). A bare top-level domain such as `.com`, a
/// registry suffix such as `.co.uk` and a shared-hosting suffix such as `github.io` never belong to one site.
/// There is no public suffix list in the platform, so this is a conservative approximation, not the list itself.
nonisolated enum SiteCookieDomains {
    static func owns(cookieDomain: String, siteHost: String?) -> Bool {
        guard let host = normalized(siteHost),
              let domain = normalized(cookieDomain.hasPrefix(".") ? String(cookieDomain.dropFirst()) : cookieDomain)
        else { return false }
        if domain == host || domain.hasSuffix("." + host) { return true }
        return host.hasSuffix("." + domain) && !isPublicSuffixLike(domain)
    }

    static func isPublicSuffixLike(_ domain: String) -> Bool {
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) else { return true }
        if sharedHostingSuffixes.contains(domain) { return true }
        return labels.count == 2 && labels[1].count == 2 && registryLabels.contains(String(labels[0]))
    }

    private static let registryLabels: Set<String> = [
        "co", "com", "org", "net", "gov", "edu", "ac", "or", "ne", "go", "gob", "mil", "ltd", "plc", "sch", "nom"
    ]

    private static let sharedHostingSuffixes: Set<String> = [
        "github.io", "gitlab.io", "pages.dev", "workers.dev", "r2.dev", "netlify.app", "vercel.app", "herokuapp.com",
        "blogspot.com", "wordpress.com", "appspot.com", "web.app", "firebaseapp.com", "azurewebsites.net",
        "cloudfront.net", "amazonaws.com", "fly.dev", "onrender.com", "glitch.me", "repl.co", "myshopify.com"
    ]

    private static func normalized(_ host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }
}

/// The part of a WebKit cookie store the coordinator uses. Tests script it; production wraps `WKHTTPCookieStore`.
@MainActor
protocol SourceCookieStore: AnyObject {
    /// Every cookie in the store, or nil when the store could not be read. Never a partial list.
    func readAll() async -> [HTTPCookie]?
    func set(_ cookie: HTTPCookie) async
    func delete(_ cookie: HTTPCookie) async
    func observe(_ onChange: @escaping @MainActor () -> Void)
    func stopObserving()
}

@MainActor
final class WebKitSourceCookieStore: NSObject, SourceCookieStore, WKHTTPCookieStoreObserver {
    private let store: WKHTTPCookieStore
    private var onChange: (@MainActor () -> Void)?

    init(_ store: WKHTTPCookieStore) {
        self.store = store
        super.init()
    }

    func readAll() async -> [HTTPCookie]? { await store.allCookies() }
    func set(_ cookie: HTTPCookie) async { await store.setCookie(cookie) }
    func delete(_ cookie: HTTPCookie) async { await store.deleteCookie(cookie) }

    func observe(_ onChange: @escaping @MainActor () -> Void) {
        guard self.onChange == nil else { return }
        self.onChange = onChange
        store.add(self)
    }

    func stopObserving() {
        guard onChange != nil else { return }
        store.remove(self)
        onChange = nil
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.onChange?() }
    }
}

/// Keeps one source's jar and one nonpersistent WebKit cookie store in step for one site partition, without ever
/// giving the page more than the jar granted or the jar more than the page set.
///
/// - Jar to WebKit (`hydrate()`): only cookies on the partition's domains, and only as restrictive mirrors (Secure,
///   HttpOnly, SameSite=Lax). `cf_clearance` is never mirrored either way: it stays in the isolated WebKit store.
/// - WebKit to jar: a full `getAllCookies` snapshot after every store notification, diffed against what the two sides
///   last agreed on. Deletions and expiry propagate because absence is read from a complete snapshot. A snapshot is
///   never taken before the baseline exists, never mixed with a mirroring pass (jobs are serial), and a failed read
///   changes nothing, so a partial or missing read is never taken for a deletion.
/// - Every jar write captures the jar's write generation before the snapshot is read and commits with it, so a clear
///   that lands meanwhile wins; the coordinator then retires. `retire()` (called by the owner on a clear) ends all
///   writes at once, even those whose snapshot is already in flight.
@MainActor
final class SourceCookieCoordinator {
    struct BarrierResult: Sendable, Equatable {
        /// The store's state as of the call has been read and reconciled with the jar.
        let applied: Bool
        /// Every reconciled change reached the Keychain. False after a Keychain failure: the change stays applied
        /// to WebKit and is retried by the next barrier, never rolled back.
        let persisted: Bool
    }

    /// An open observation of cookie writes. Cheap to copy; obtained from `beginWatchWindow()`.
    struct WatchWindow: Sendable {
        fileprivate let jarRevision: UInt64
        fileprivate let webKitMark: UInt64
        /// False when the state at the window's start could not be reconciled: any answer is then `.indeterminate`.
        let isReliable: Bool
    }

    struct WriteReport: Sendable, Equatable {
        let observation: CookieWriteObservation
        let persisted: Bool
    }

    /// What identifies a store's cookie across reads and what decides whether it changed.
    private struct Stamp: Equatable {
        let value: String
        let expires: Date?
        let secure: Bool
        let httpOnly: Bool
        let sameSite: String?

        init(_ cookie: HTTPCookie) {
            value = cookie.value
            expires = cookie.expiresDate
            secure = cookie.isSecure
            httpOnly = cookie.isHTTPOnly
            sameSite = cookie.sameSitePolicy?.rawValue
        }

        /// Value and expiry only: attributes the mirror forces never count as a change a site made. WebKit stores
        /// whole seconds, so a sub-second difference is not a change either.
        func sameContent(as other: Stamp) -> Bool {
            value == other.value && Self.sameExpiry(expires, other.expires)
        }

        static func sameExpiry(_ lhs: Date?, _ rhs: Date?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) < 1
            default: return false
            }
        }
    }

    private struct ObservedWrite {
        let mark: UInt64
        let identity: CookieIdentity
        let secure: Bool
    }

    /// Names that stay in the isolated WebKit store: a clearance is bound to that store's challenge and agent.
    static let isolatedCookieNames: Set<String> = ["cf_clearance"]
    private static let observedLogCapacity = 256

    let pluginID: String
    /// `https://host[:port]` of the partition.
    let site: String
    private let host: String
    private let jar: PluginCookieJar
    private let store: any SourceCookieStore
    private let now: @Sendable () -> Date
    private let onRetire: @MainActor (SourceCookieCoordinator) -> Void

    private(set) var isHydrated = false
    private(set) var isRetired = false
    /// Cookies of the store as of the last reconciliation: all domains, for the write log; owned ones also say
    /// what the jar was given.
    private var baseline: [CookieIdentity: Stamp] = [:]
    private var observedLog: [ObservedWrite] = []
    private var observedMark: UInt64 = 0
    private var observedFloor: UInt64 = 0
    private var tail: Task<Void, Never> = Task {}
    private var queuedSync: Task<BarrierResult, Never>?
    private var isObserving = false
    private let writerEpoch: PluginCookieJar.WriterEpoch
    private let authorizationScope: UUID?

    /// Nil unless `site` is an https origin without credentials.
    init?(
        pluginID: String, site: String, cookieJar: PluginCookieJar, store: any SourceCookieStore,
        now: @escaping @Sendable () -> Date = Date.init,
        authorizationScope: UUID? = nil,
        onRetire: @escaping @MainActor (SourceCookieCoordinator) -> Void = { _ in }
    ) {
        guard let url = URL(string: site), let origin = AppNetModule.siteOrigin(of: url),
              let host = url.host?.lowercased() else { return nil }
        self.pluginID = pluginID
        self.site = origin
        self.host = host
        self.jar = cookieJar
        self.writerEpoch = cookieJar.captureWriterEpoch(pluginID: pluginID)
        self.authorizationScope = authorizationScope
        self.store = store
        self.now = now
        self.onRetire = onRetire
    }

    // MARK: Lifecycle
    var hasCurrentAuthority: Bool {
        !isRetired && jar.isCurrent(writerEpoch)
            && (authorizationScope.map { jar.authorizes(pluginID: pluginID, scope: $0) } ?? true)
    }

    private func validateWriter() -> Bool {
        guard hasCurrentAuthority else { retire(); return false }
        return true
    }

    /// Ends every write of this coordinator, including those of a snapshot already being read. Idempotent.
    func retire() {
        guard !isRetired else { return }
        isRetired = true
        isHydrated = false
        store.stopObserving()
        isObserving = false
        baseline.removeAll()
        onRetire(self)
    }

    /// Seeds the store with the partition's jar cookies and starts following the store. Safe to call again before
    /// each page: it first reconciles pending page changes into the jar, so a cookie the page deleted is never
    /// restored. False when the jar or store could not be read, or a clear retired this coordinator; nothing is
    /// then mirrored or synchronized.
    @discardableResult
    func hydrate() async -> Bool {
        guard validateWriter() else { return false }
        return await enqueue { [self] in await performHydrate() }.value
    }

    /// Waits for the store's state as of this call to be reconciled with the jar.
    func barrier() async -> BarrierResult {
        await scheduleSync().value
    }

    // MARK: Watch windows

    /// Starts watching for cookie writes. Pending earlier changes are reconciled first, so a cookie written before
    /// the window never counts as written in it.
    func beginWatchWindow() async -> WatchWindow {
        let result = await barrier()
        return WatchWindow(jarRevision: jar.revision, webKitMark: observedMark, isReliable: result.applied)
    }

    /// Whether a cookie named `name` that would be sent to `url` was written, by WebKit or over HTTP, since `window`
    /// began. A cookie that merely exists never counts; a rewrite WebKit made with identical content and attributes
    /// is not visible in a snapshot (HTTP and sign-in rewrites are, through the jar's own log).
    func observeWrite(named name: String, for url: URL, since window: WatchWindow) async -> WriteReport {
        let result = await barrier()
        guard window.isReliable, result.applied, !isRetired else {
            return WriteReport(observation: .indeterminate, persisted: result.persisted)
        }
        let host = PluginCookieJar.normalizedHost(url.host)
        let isSecure = url.scheme?.lowercased() == "https"
        let path = url.path.isEmpty ? "/" : url.path
        let webKit: CookieWriteObservation
        if observedFloor > window.webKitMark {
            webKit = .indeterminate
        } else {
            let written = host.map { host in
                observedLog.contains { entry in
                    entry.mark > window.webKitMark && entry.identity.name == name
                        && PluginCookieJar.domain(entry.identity.domain, matches: host)
                        && PluginCookieJar.path(entry.identity.path, matches: path)
                        && (!entry.secure || isSecure)
                }
            } ?? false
            webKit = written ? .written : .notWritten
        }
        let http = jar.wasCookieWritten(pluginID: pluginID, name: name, for: url, after: window.jarRevision)
        let observation: CookieWriteObservation
        if webKit == .written || http == .written {
            observation = .written
        } else if webKit == .indeterminate || http == .indeterminate {
            observation = .indeterminate
        } else {
            observation = .notWritten
        }
        return WriteReport(observation: observation, persisted: result.persisted)
    }

    // MARK: Serial jobs

    private func enqueue<T: Sendable>(_ work: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous.value
            return await work()
        }
        tail = Task { @MainActor in _ = await task.value }
        return task
    }

    /// A sync not yet started serves every request made before it starts: its read happens after them all.
    private func scheduleSync() -> Task<BarrierResult, Never> {
        if let queuedSync { return queuedSync }
        let task = enqueue { [self] in
            queuedSync = nil
            return await performSync()
        }
        queuedSync = task
        return task
    }

    private func storeDidChange() {
        guard isHydrated, validateWriter() else { return }
        _ = scheduleSync()
    }

    // MARK: Hydration

    private func performHydrate() async -> Bool {
        guard validateWriter() else { return false }
        if !isObserving {
            isObserving = true
            store.observe { [weak self] in self?.storeDidChange() }
        }
        if isHydrated {
            let result = await performSync()
            guard result.applied, result.persisted else { return false }
        }
        guard case let .available(records) = jar.records(pluginID: pluginID) else { return false }
        let date = now()
        var desired: [CookieIdentity: PluginCookieRecord] = [:]
        for record in records where isMirrored(domain: record.domain, name: record.name) {
            desired[record.identity] = record
        }
        for (identity, record) in desired {
            guard let mirror = Self.restrictiveMirror(of: record, now: date) else { continue }
            if let known = baseline[identity], known.sameContent(as: Stamp(mirror)) { continue }
            await store.set(mirror)
            guard validateWriter() else { return false }
        }
        if isHydrated {
            for identity in baseline.keys
            where isMirrored(domain: identity.domain, name: identity.name) && desired[identity] == nil {
                guard let gone = HTTPCookie(properties: [
                    .name: identity.name, .value: "", .domain: identity.domain, .path: identity.path
                ]) else { continue }
                await store.delete(gone)
                guard validateWriter() else { return false }
            }
        }
        guard let snapshot = await store.readAll() else { return false }
        guard validateWriter() else { return false }
        var next: [CookieIdentity: Stamp] = [:]
        var unreconciled = false
        for cookie in snapshot {
            let identity = CookieIdentity(cookie)
            let stamp = Stamp(cookie)
            if isMirrored(domain: identity.domain, name: identity.name) {
                // A cookie the page set meanwhile is not what the jar holds: leave it out of the baseline so the
                // next reconciliation writes it, instead of absorbing it silently.
                guard let record = desired[identity], let expected = Self.restrictiveMirror(of: record, now: date),
                      stamp.sameContent(as: Stamp(expected)) else { unreconciled = true; continue }
            }
            next[identity] = stamp
        }
        baseline = next
        isHydrated = true
        if unreconciled { _ = scheduleSync() }
        return true
    }

    /// The jar's cookie as the page may see it: Secure, HttpOnly and SameSite=Lax whatever the site said.
    nonisolated static func restrictiveMirror(of record: PluginCookieRecord, now: Date) -> HTTPCookie? {
        if let expires = record.expires, expires <= now { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: record.name, .value: record.value, .domain: record.domain, .path: record.path,
            .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE",
            .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax
        ]
        if let expires = record.expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)
    }

    private func isMirrored(domain: String, name: String) -> Bool {
        !Self.isolatedCookieNames.contains(name) && SiteCookieDomains.owns(cookieDomain: domain, siteHost: host)
    }

    // MARK: Reconciliation

    private func performSync() async -> BarrierResult {
        guard isHydrated, validateWriter() else { return BarrierResult(applied: false, persisted: false) }
        guard let snapshot = await store.readAll() else {
            return BarrierResult(applied: false, persisted: false)
        }
        guard validateWriter(), isHydrated else { return BarrierResult(applied: false, persisted: false) }
        let date = now()
        var current: [CookieIdentity: (cookie: HTTPCookie, stamp: Stamp)] = [:]
        for cookie in snapshot where !(cookie.expiresDate.map { $0 <= date } ?? false) {
            current[CookieIdentity(cookie)] = (cookie, Stamp(cookie))
        }

        var toStore: [HTTPCookie] = []
        var toRemove: Set<CookieIdentity> = []
        var changed: [CookieIdentity] = []
        for (identity, entry) in current {
            let previous = baseline[identity]
            if previous != entry.stamp { changed.append(identity) }
            guard isMirrored(domain: identity.domain, name: identity.name) else { continue }
            if previous.map({ $0.sameContent(as: entry.stamp) }) != true { toStore.append(entry.cookie) }
        }
        for identity in baseline.keys where current[identity] == nil
            && isMirrored(domain: identity.domain, name: identity.name) {
            toRemove.insert(identity)
        }

        var persisted = true
        var next = current.mapValues(\.stamp)
        if !toStore.isEmpty {
            do {
                guard try jar.store(toStore, ifCurrent: writerEpoch) else {
                    retire()
                    return BarrierResult(applied: false, persisted: false)
                }
            } catch {
                persisted = false
                for cookie in toStore { next[CookieIdentity(cookie)] = baseline[CookieIdentity(cookie)] }
            }
        }
        if !toRemove.isEmpty {
            do {
                guard try jar.remove(toRemove, ifCurrent: writerEpoch) else {
                    retire()
                    return BarrierResult(applied: false, persisted: false)
                }
            } catch {
                persisted = false
                for identity in toRemove { next[identity] = baseline[identity] }
            }
        }
        for identity in changed { record(identity, secure: current[identity]?.stamp.secure ?? false) }
        baseline = next
        return BarrierResult(applied: true, persisted: persisted)
    }

    private func record(_ identity: CookieIdentity, secure: Bool) {
        observedMark &+= 1
        observedLog.append(ObservedWrite(mark: observedMark, identity: identity, secure: secure))
        if observedLog.count > Self.observedLogCapacity {
            let dropped = observedLog.count - Self.observedLogCapacity
            observedFloor = observedLog[dropped - 1].mark
            observedLog.removeFirst(dropped)
        }
    }
}
