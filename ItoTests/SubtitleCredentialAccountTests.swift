import Foundation
import Security
import Testing
import ito_runner
@testable import Ito

@Suite(.serialized)
struct SubtitleCredentialAccountTests {
    private let service = "test.subtitles.credential"

    @Test func accountSecretRoundTripsForEveryAccount() async throws {
        let client = InMemoryKeychainClient()
        let store = SubtitleCredentialStore(service: service, client: client)

        for account in SubtitleCredentialAccount.allCases {
            try await store.setAccountSecret("value-\(account.rawValue)", for: account)
        }

        for account in SubtitleCredentialAccount.allCases {
            let stored = try await store.accountSecret(account)
            #expect(stored == "value-\(account.rawValue)")
        }
    }

    @Test func overwritingAnAccountSecretReturnsTheLatestValue() async throws {
        let client = InMemoryKeychainClient()
        let store = SubtitleCredentialStore(service: service, client: client)

        try await store.setAccountSecret("first", for: .openSubtitlesPassword)
        try await store.setAccountSecret("second", for: .openSubtitlesPassword)

        let stored = try await store.accountSecret(.openSubtitlesPassword)
        #expect(stored == "second")
    }

    @Test func removingAnAccountSecretClearsIt() async throws {
        let client = InMemoryKeychainClient()
        let store = SubtitleCredentialStore(service: service, client: client)
        try await store.setAccountSecret("user", for: .openSubtitlesUsername)

        try await store.removeAccountSecret(.openSubtitlesUsername)

        let stored = try await store.accountSecret(.openSubtitlesUsername)
        #expect(stored == nil)
    }

    @Test func removingAnAbsentAccountSecretSucceeds() async throws {
        let store = SubtitleCredentialStore(service: service, client: InMemoryKeychainClient())

        try await store.removeAccountSecret(.openSubtitlesUsername)

        let stored = try await store.accountSecret(.openSubtitlesUsername)
        #expect(stored == nil)
    }

    @Test func removeAllKeysClearsAccountSecretsAndProviderKeys() async throws {
        let store = SubtitleCredentialStore(service: service, client: InMemoryKeychainClient())
        try await store.setAccountSecret("user", for: .openSubtitlesUsername)
        try await store.setAccountSecret("pass", for: .openSubtitlesPassword)
        try await store.setKey("jimaku-key", for: .jimaku)

        try await store.removeAllKeys()

        let username = try await store.accountSecret(.openSubtitlesUsername)
        let password = try await store.accountSecret(.openSubtitlesPassword)
        let jimakuKey = try await store.key(for: .jimaku)
        #expect(username == nil)
        #expect(password == nil)
        #expect(jimakuKey == nil)
    }

    @Test func emptyAccountSecretIsRejectedWithoutTouchingTheKeychain() async {
        let client = InMemoryKeychainClient()
        let store = SubtitleCredentialStore(service: service, client: client)

        let error = await storeError { try await store.setAccountSecret("", for: .openSubtitlesUsername) }

        #expect(isInvalidData(error))
        #expect(client.writeCount == 0)
    }

    @Test func accountSecretDoesNotCollideWithAProviderKey() async throws {
        let store = SubtitleCredentialStore(service: service, client: InMemoryKeychainClient())
        try await store.setKey("provider-key", for: .opensubtitles)
        try await store.setAccountSecret("account-user", for: .openSubtitlesUsername)

        try await store.removeAccountSecret(.openSubtitlesUsername)

        let opensubtitlesKey = try await store.key(for: .opensubtitles)
        let username = try await store.accountSecret(.openSubtitlesUsername)
        #expect(opensubtitlesKey == "provider-key")
        #expect(username == nil)
    }

    @Test func storedEmptyDataIsReportedAsInvalidRatherThanReturnedEmpty() async {
        let client = InMemoryKeychainClient()
        client.forceNextRead = (errSecSuccess, Data())
        let store = SubtitleCredentialStore(service: service, client: client)

        let error = await storeError { try await store.accountSecret(.openSubtitlesUsername) }

        #expect(isInvalidData(error))
    }

    @Test func deniedKeychainAccessSurfacesAsAccessDenied() async {
        let client = InMemoryKeychainClient()
        client.forceNextRead = (errSecAuthFailed, nil)
        let store = SubtitleCredentialStore(service: service, client: client)

        let error = await storeError { try await store.accountSecret(.openSubtitlesPassword) }

        #expect(isAccessDenied(error))
    }

    @Test func credentialSourceReturnsNilWhenTheReadFails() async {
        let client = InMemoryKeychainClient()
        client.forceNextRead = (errSecAuthFailed, nil)
        let store = SubtitleCredentialStore(service: service, client: client)

        let credential = await store.credential(for: .jimaku)

        #expect(credential == nil)
    }

    @Test func credentialEpochAdvancesOnEverySuccessfulChange() async throws {
        let store = SubtitleCredentialStore(service: service, client: InMemoryKeychainClient())
        let initial = await store.credentialEpoch

        try await store.setAccountSecret("user", for: .openSubtitlesUsername)
        let afterSet = await store.credentialEpoch
        try await store.removeAccountSecret(.openSubtitlesUsername)
        let afterRemove = await store.credentialEpoch

        #expect(afterSet != initial)
        #expect(afterRemove != afterSet)
    }

    // MARK: - Helpers

    private func storeError<T>(_ body: () async throws -> T) async -> SubtitleCredentialStoreError? {
        do {
            _ = try await body()
            return nil
        } catch let error as SubtitleCredentialStoreError {
            return error
        } catch {
            return nil
        }
    }

    private func isInvalidData(_ error: SubtitleCredentialStoreError?) -> Bool {
        if case .invalidData? = error { return true }
        return false
    }

    private func isAccessDenied(_ error: SubtitleCredentialStoreError?) -> Bool {
        if case .accessDenied? = error { return true }
        return false
    }
}

/// In-memory stand-in for the system keychain. Keys are `service/account`, matching the store's own addressing.
nonisolated private final class InMemoryKeychainClient: KeychainSecurityClient, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var writes = 0
    /// When set, the next `copyTokenData` returns this status and data instead of the stored item.
    private var pendingRead: (OSStatus, Data?)?

    var writeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }

    var forceNextRead: (OSStatus, Data?)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return pendingRead
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            pendingRead = newValue
        }
    }

    func copyTokenData(service: String, account: String) -> (OSStatus, Data?) {
        lock.lock()
        defer { lock.unlock() }
        if let forced = pendingRead {
            pendingRead = nil
            return forced
        }
        guard let data = items[Self.key(service, account)] else {
            return (errSecItemNotFound, nil)
        }
        return (errSecSuccess, data)
    }

    func updateTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        writes += 1
        let key = Self.key(service, account)
        guard items[key] != nil else { return errSecItemNotFound }
        items[key] = data
        return errSecSuccess
    }

    func addTokenData(_ data: Data, service: String, account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        writes += 1
        let key = Self.key(service, account)
        guard items[key] == nil else { return errSecDuplicateItem }
        items[key] = data
        return errSecSuccess
    }

    func deleteTokenData(service: String, account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(service, account)
        guard items.removeValue(forKey: key) != nil else { return errSecItemNotFound }
        return errSecSuccess
    }

    private static func key(_ service: String, _ account: String) -> String {
        "\(service)/\(account)"
    }
}
