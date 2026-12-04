import Combine
import Foundation
import Security

/// Website cookies of each plugin: what a source's site set on its responses and what the user's
/// sign-in left behind. Kept in the Keychain, one item per plugin, so one source never sees
/// another's session and backups never carry them. Cookie names and values are never logged.
nonisolated public final class PluginCookieJar: @unchecked Sendable {
    public static let productionService = "moe.itoapp.ito.plugin-cookies"

    private let keychain: any PluginSecretKeychain
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// Stored cookies by plugin id; each plugin's item is read from the Keychain once.
    private var cache: [String: [PluginCookieRecord]] = [:]
    /// Retires response writers when site data is cleared, even if their response has already completed.
    private var writeGeneration: UInt64 = 0
    /// WebKit/draft epochs are source-specific: another source's rotation must not detach a live page's store.
    private var writerGeneration: UInt64 = 0
    private var pluginWriterGenerations: [String: UInt64] = [:]
    private var authorizationContexts: PluginNetworkContexts?
    private var authorizationObservation: AnyCancellable?
    private let writerChanges = PassthroughSubject<Void, Never>()
    var writerRetirements: AnyPublisher<Void, Never> { writerChanges.eraseToAnyPublisher() }

    struct WriterEpoch: Sendable {
        fileprivate let generation: UInt64
        fileprivate let pluginID: String
        fileprivate let pluginGeneration: UInt64
        fileprivate let authorizationScope: UUID?
    }

    /// Production binds at settings bootstrap, and a runtime rebuild (retry, restore) binds the same long-lived jar to
    /// the new runtime's contexts: the old contexts' observation ends and every old writer epoch dies with it.
    /// Scope changes synchronously revoke writer epochs, including HTTP generations, before the publisher returns.
    func bindAuthorization(to contexts: PluginNetworkContexts) {
        lock.lock()
        if authorizationContexts === contexts {
            lock.unlock()
            return
        }
        let previous = authorizationObservation
        authorizationContexts = contexts
        writeGeneration &+= 1
        writerGeneration &+= 1
        authorizationObservation = contexts.scopeChanges.sink { [weak self, weak contexts] in
            guard let self, let contexts else { return }
            self.authorizationDidChange(from: contexts)
        }
        lock.unlock()
        previous?.cancel()
        writerChanges.send(())
    }

    private func authorizationDidChange(from contexts: PluginNetworkContexts) {
        let isCurrent = lock.withLock { () -> Bool in
            guard authorizationContexts === contexts else { return false }
            writeGeneration &+= 1
            return true
        }
        if isCurrent { writerChanges.send(()) }
    }

    func captureWriterEpoch(pluginID: String) -> WriterEpoch {
        lock.withLock {
            WriterEpoch(generation: writerGeneration, pluginID: pluginID,
                        pluginGeneration: pluginWriterGenerations[pluginID] ?? 0,
                        authorizationScope: authorizationContexts?.liveScope(pluginID: pluginID))
        }
    }

    func isCurrent(_ epoch: WriterEpoch) -> Bool {
        lock.withLock { isCurrentLocked(epoch) }
    }

    private func isCurrentLocked(_ epoch: WriterEpoch) -> Bool {
        epoch.generation == writerGeneration
            && epoch.pluginGeneration == (pluginWriterGenerations[epoch.pluginID] ?? 0)
            && epoch.authorizationScope == authorizationContexts?.liveScope(pluginID: epoch.pluginID)
    }
    /// Unbound preview/test jars have no account authority; production jars are bound during settings bootstrap.
    func authorizes(pluginID: String, scope: UUID) -> Bool {
        lock.withLock {
            authorizationContexts.map { $0.liveScope(pluginID: pluginID) == scope } ?? true
        }
    }

    func store(_ cookies: [HTTPCookie], ifCurrent epoch: WriterEpoch) throws -> Bool {
        try lock.withLock {
            guard isCurrentLocked(epoch) else { return false }
            try storeLocked(cookies, pluginID: epoch.pluginID)
            return true
        }
    }

    func remove(_ identities: Set<CookieIdentity>, ifCurrent epoch: WriterEpoch) throws -> Bool {
        try lock.withLock {
            guard isCurrentLocked(epoch) else { return false }
            try removeLocked(identities, pluginID: epoch.pluginID)
            return true
        }
    }
    /// Recent cookie writes by plugin: identities only, never values. In memory, bounded.
    private var writeLog: [String: [WriteLogEntry]] = [:]
    private var logRevision: UInt64 = 0
    /// Per plugin, the newest revision whose entries are gone (trimmed or cleared).
    private var logFloor: [String: UInt64] = [:]
    /// The revision of the last clear of every plugin's cookies.
    private var logClearFloor: UInt64 = 0
    private static let writeLogCapacity = 512

    private struct WriteLogEntry {
        enum Kind { case written, removed }
        let revision: UInt64
        let identity: CookieIdentity
        let secure: Bool
        let kind: Kind
    }

    public init(
        keychain: any PluginSecretKeychain = SystemPluginSecretKeychain(service: PluginCookieJar.productionService),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.keychain = keychain
        self.now = now
    }

    /// Cookies of `pluginID` that a browser would send to `url`: unexpired, on the url's host or a
    /// parent domain of it, on a path prefix of it, and secure ones over https only. A jar that
    /// cannot be read reads as empty here; use `read(pluginID:for:)` where absence must be certain.
    public func cookies(pluginID: String, for url: URL) -> [HTTPCookie] {
        read(pluginID: pluginID, for: url).value ?? []
    }

    /// Like `cookies(pluginID:for:)`, but a jar that could not be read (a locked Keychain) is
    /// `.unavailable`, never an empty list.
    func read(pluginID: String, for url: URL) -> CookieJarRead<[HTTPCookie]> {
        records(pluginID: pluginID, matching: url).map { $0.compactMap(\.httpCookie) }
    }

    /// Whether a cookie named `name` would be sent to `url`. Values are never returned.
    func contains(pluginID: String, name: String, for url: URL) -> CookieJarRead<Bool> {
        records(pluginID: pluginID, matching: url).map { $0.contains { $0.name == name } }
    }

    /// Every unexpired cookie of `pluginID` with its metadata, or `.unavailable` when unreadable.
    func records(pluginID: String) -> CookieJarRead<[PluginCookieRecord]> {
        let date = now()
        lock.lock()
        defer { lock.unlock() }
        switch load(pluginID) {
        case let .success(stored):
            return .available(stored.filter { $0.expires.map { $0 > date } ?? true })
        case .failure:
            return .unavailable
        }
    }

    private func records(pluginID: String, matching url: URL) -> CookieJarRead<[PluginCookieRecord]> {
        guard let host = Self.normalizedHost(url.host) else { return .available([]) }
        let isSecure = url.scheme?.lowercased() == "https"
        let path = url.path.isEmpty ? "/" : url.path
        return records(pluginID: pluginID).map { stored in
            stored.filter { Self.record($0, isSentTo: host, path: path, secure: isSecure) }
        }
    }

    /// Adds or replaces cookies by name, domain and path; an already expired cookie removes the
    /// stored one, as a site does to sign out.
    public func store(_ cookies: [HTTPCookie], pluginID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try storeLocked(cookies, pluginID: pluginID)
    }

    func captureWriteGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return writeGeneration
    }

    /// Admission and storage share the clear's lock: a response captured before a clear cannot restore cookies.
    func store(_ cookies: [HTTPCookie], pluginID: String, ifCurrent generation: UInt64) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == writeGeneration else { return false }
        try storeLocked(cookies, pluginID: pluginID)
        return true
    }

    /// Removes cookies by identity, for a deletion observed outside the HTTP path. Like the guarded
    /// store, it is refused (false) once a clear has retired `generation`.
    func remove(_ identities: Set<CookieIdentity>, pluginID: String, ifCurrent generation: UInt64) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == writeGeneration else { return false }
        try removeLocked(identities, pluginID: pluginID)
        return true
    }

    private func removeLocked(_ identities: Set<CookieIdentity>, pluginID: String) throws {
        guard !identities.isEmpty else { return }
        let previous = try loadLocked(pluginID)
        let stored = previous.filter { !identities.contains($0.identity) }
        try commitLocked(stored, previous: previous, pluginID: pluginID)
        for identity in identities where previous.contains(where: { $0.identity == identity }) {
            log(identity, secure: false, kind: .removed, pluginID: pluginID)
        }
    }

    /// The position of the write log. A later `wasCookieWritten(…after:)` sees only writes made after it.
    var revision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return logRevision
    }

    /// Whether a cookie named `name` that would be sent to `url` was written, by a response, a
    /// sign-in or a synchronized web view, after `revision`. An identical rewrite counts; a cookie
    /// that merely exists never does. `.indeterminate` when the log no longer reaches back that far
    /// (older entries were trimmed, or the plugin's cookies were cleared since).
    func wasCookieWritten(pluginID: String, name: String, for url: URL, after revision: UInt64) -> CookieWriteObservation {
        guard let host = Self.normalizedHost(url.host) else { return .notWritten }
        let isSecure = url.scheme?.lowercased() == "https"
        let path = url.path.isEmpty ? "/" : url.path
        lock.lock()
        defer { lock.unlock() }
        if max(logFloor[pluginID] ?? 0, logClearFloor) > revision { return .indeterminate }
        let written = (writeLog[pluginID] ?? []).contains { entry in
            entry.revision > revision && entry.kind == .written && entry.identity.name == name
                && Self.domain(entry.identity.domain, matches: host)
                && Self.path(entry.identity.path, matches: path)
                && (!entry.secure || isSecure)
        }
        return written ? .written : .notWritten
    }

    private func storeLocked(_ cookies: [HTTPCookie], pluginID: String) throws {
        guard !cookies.isEmpty else { return }
        let date = now()
        let previous = try loadLocked(pluginID)
        var stored = previous
        for cookie in cookies {
            let incoming = PluginCookieRecord(cookie)
            stored.removeAll { $0.identity == incoming.identity }
            if incoming.expires.map({ $0 > date }) ?? true {
                stored.append(incoming)
            }
        }
        stored.removeAll { $0.expires.map { $0 <= date } ?? false }
        try commitLocked(stored, previous: previous, pluginID: pluginID)
        // Logged after the commit and even when the content is identical: "written" means the site
        // or the user set it again, which a mere pre-existing cookie never did.
        for cookie in cookies {
            let incoming = PluginCookieRecord(cookie)
            let isLive = incoming.expires.map { $0 > date } ?? true
            log(incoming.identity, secure: incoming.secure, kind: isLive ? .written : .removed, pluginID: pluginID)
        }
    }

    /// Sites that resend the same cookie on every response cost no Keychain write.
    private func commitLocked(_ stored: [PluginCookieRecord], previous: [PluginCookieRecord], pluginID: String) throws {
        guard Set(stored) != Set(previous) else { return }
        let status: OSStatus
        if stored.isEmpty {
            status = keychain.delete(account: pluginID)
        } else {
            status = keychain.setData(try JSONEncoder().encode(stored), account: pluginID)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            cache.removeValue(forKey: pluginID)
            throw PluginSecretStoreError(status: status)
        }
        cache[pluginID] = stored
    }

    private func log(_ identity: CookieIdentity, secure: Bool, kind: WriteLogEntry.Kind, pluginID: String) {
        logRevision &+= 1
        var entries = writeLog[pluginID] ?? []
        entries.append(WriteLogEntry(revision: logRevision, identity: identity, secure: secure, kind: kind))
        if entries.count > Self.writeLogCapacity {
            let dropped = entries.count - Self.writeLogCapacity
            logFloor[pluginID] = entries[dropped - 1].revision
            entries.removeFirst(dropped)
        }
        writeLog[pluginID] = entries
    }

    /// Removes one plugin's cookies, for example when the user deletes the plugin.
    public func removeAll(pluginID: String) throws {
        lock.lock()
        defer {
            lock.unlock()
            writerChanges.send(())
        }
        writeGeneration &+= 1
        pluginWriterGenerations[pluginID, default: 0] &+= 1
        resetLog(pluginID)
        let status = keychain.delete(account: pluginID)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            cache.removeValue(forKey: pluginID)
            throw PluginSecretStoreError(status: status)
        }
        cache[pluginID] = []
    }

    /// Removes every plugin's cookies.
    public func removeEveryPlugin() throws {
        lock.lock()
        defer {
            lock.unlock()
            writerChanges.send(())
        }
        writeGeneration &+= 1
        writerGeneration &+= 1
        for pluginID in Set(writeLog.keys).union(logFloor.keys) { resetLog(pluginID) }
        logRevision &+= 1
        logClearFloor = logRevision
        let status = keychain.deleteAll()
        guard status == errSecSuccess || status == errSecItemNotFound else {
            cache.removeAll()
            throw PluginSecretStoreError(status: status)
        }
        cache.removeAll()
    }

    /// A clear ends every write window that began before it.
    private func resetLog(_ pluginID: String) {
        logRevision &+= 1
        writeLog[pluginID] = nil
        logFloor[pluginID] = logRevision
    }

    private func loadLocked(_ pluginID: String) throws -> [PluginCookieRecord] {
        try load(pluginID).get()
    }

    /// Callers hold `lock`. A locked Keychain (background launch) is a failure, not an empty jar, and
    /// is not cached, so the next request reads it again.
    private func load(_ pluginID: String) -> Result<[PluginCookieRecord], PluginSecretStoreError> {
        if let cached = cache[pluginID] { return .success(cached) }
        let (status, data) = keychain.data(account: pluginID)
        switch status {
        case errSecSuccess:
            guard let data, let stored = try? JSONDecoder().decode([PluginCookieRecord].self, from: data) else {
                return .failure(PluginSecretStoreError(status: errSecDecode))
            }
            cache[pluginID] = stored
            return .success(stored)
        case errSecItemNotFound:
            cache[pluginID] = []
            return .success([])
        default:
            return .failure(PluginSecretStoreError(status: status))
        }
    }

    private static func record(_ record: PluginCookieRecord, isSentTo host: String, path: String, secure: Bool) -> Bool {
        domain(record.domain, matches: host) && Self.path(record.path, matches: path) && (!record.secure || secure)
    }

    /// True when a cookie for `domain` may be sent to `host`. A domain cookie (`.example.com`)
    /// goes to that host and its subdomains; a host-only cookie (`example.com`, set without a
    /// Domain attribute) goes to that exact host only.
    static func domain(_ domain: String, matches host: String) -> Bool {
        let isDomainCookie = domain.hasPrefix(".")
        guard let cookieHost = normalizedHost(isDomainCookie ? String(domain.dropFirst()) : domain) else {
            return false
        }
        return host == cookieHost || (isDomainCookie && host.hasSuffix("." + cookieHost))
    }

    static func path(_ cookiePath: String, matches path: String) -> Bool {
        let cookiePath = cookiePath.isEmpty ? "/" : cookiePath
        guard path.hasPrefix(cookiePath) else { return false }
        return cookiePath.hasSuffix("/") || path.count == cookiePath.count
            || path[path.index(path.startIndex, offsetBy: cookiePath.count)] == "/"
    }

    static func normalizedHost(_ host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }
}

/// A cookie's identity as browsers define it. Domain and host-only cookies of the same name are different cookies.
nonisolated struct CookieIdentity: Hashable, Sendable {
    let name: String
    let domain: String
    let path: String

    init(name: String, domain: String, path: String) {
        self.name = name
        self.domain = domain.lowercased()
        self.path = path.isEmpty ? "/" : path
    }

    init(_ cookie: HTTPCookie) {
        self.init(name: cookie.name, domain: cookie.domain, path: cookie.path)
    }
}

/// A read of the jar that says whether it could be made. An unreadable jar is not an empty one.
nonisolated enum CookieJarRead<Value: Sendable>: Sendable {
    case available(Value)
    case unavailable

    var value: Value? {
        if case let .available(value) = self { return value }
        return nil
    }

    func map<Result: Sendable>(_ transform: (Value) -> Result) -> CookieJarRead<Result> {
        switch self {
        case let .available(value): return .available(transform(value))
        case .unavailable: return .unavailable
        }
    }
}

extension CookieJarRead: Equatable where Value: Equatable {}

/// The answer to "was this cookie written since revision R".
nonisolated enum CookieWriteObservation: Sendable, Equatable {
    case written
    case notWritten
    /// The evidence is incomplete: never read as `.notWritten`.
    case indeterminate
}

/// One cookie as kept in the Keychain. Version 1 entries have no `schema` and unknown security metadata
/// (`httpOnly`, `sameSite`, `hostOnly`, `isSession` are nil): they keep behaving as they always did. Version 2
/// entries carry all of it. Unknown keys are ignored when decoding, so an older build still reads a newer item.
nonisolated struct PluginCookieRecord: Codable, Hashable, Sendable {
    static let currentSchema = 2

    let name: String
    let value: String
    let domain: String
    let path: String
    let expires: Date?
    let secure: Bool
    let schema: Int?
    let httpOnly: Bool?
    /// "lax" or "strict"; nil with `schema == 2` means the site declared none.
    let sameSite: String?
    let hostOnly: Bool?
    let isSession: Bool?

    init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain.lowercased()
        path = cookie.path.isEmpty ? "/" : cookie.path
        expires = cookie.expiresDate
        secure = cookie.isSecure
        schema = Self.currentSchema
        httpOnly = cookie.isHTTPOnly
        sameSite = cookie.sameSitePolicy.map { $0 == .sameSiteStrict ? "strict" : "lax" }
        hostOnly = !cookie.domain.hasPrefix(".")
        isSession = cookie.expiresDate == nil
    }

    /// True for entries written before the metadata existed.
    var isLegacy: Bool { schema == nil }

    var identity: CookieIdentity { CookieIdentity(name: name, domain: domain, path: path) }

    var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path
        ]
        if let expires { properties[.expires] = expires }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        switch sameSite {
        case "strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
        case "lax": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
        default: break
        }
        return HTTPCookie(properties: properties)
    }
}
