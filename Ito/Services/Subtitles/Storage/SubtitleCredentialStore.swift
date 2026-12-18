import Foundation
import Security

/// Operation that failed in the subtitle credential Keychain store.
nonisolated enum SubtitleCredentialOperation: Equatable, Sendable {
    case read
    case update
    case add
    case delete
}

/// Typed failure from the subtitle credential store. Carries no key material.
nonisolated enum SubtitleCredentialStoreError: Error, Equatable, Sendable {
    case invalidData
    case protectedDataUnavailable(OSStatus)
    case accessDenied(OSStatus)
    case configuration(OSStatus)
    case unexpected(operation: SubtitleCredentialOperation, status: OSStatus)
}

/// Keychain accounts that are not a provider API key, such as an optional OpenSubtitles sign-in.
nonisolated enum SubtitleCredentialAccount: String, CaseIterable, Sendable {
    case openSubtitlesUsername = "opensubtitles.username"
    case openSubtitlesPassword = "opensubtitles.password"
}

/// Keychain-backed storage for subtitle provider API keys, one item per provider.
///
/// Keys never enter backups, preferences, or logs. `credentialEpoch` is replaced on every save or removal so that
/// in-flight provider requests started with an older key can be recognised as stale.
actor SubtitleCredentialStore {
    static let productionService = "moe.itoapp.ito.subtitles.credential"

    private let service: String
    private let client: any KeychainSecurityClient
    private(set) var credentialEpoch = UUID()

    init(
        service: String = SubtitleCredentialStore.productionService,
        client: any KeychainSecurityClient = SystemKeychainSecurityClient()
    ) {
        self.service = service
        self.client = client
    }

    func key(for provider: SubtitleProviderID) throws -> String? {
        try secret(account: provider.rawValue)
    }

    func setKey(_ key: String, for provider: SubtitleProviderID) throws {
        try setSecret(key, account: provider.rawValue)
    }

    func removeKey(for provider: SubtitleProviderID) throws {
        try removeSecret(account: provider.rawValue)
    }

    func accountSecret(_ account: SubtitleCredentialAccount) throws -> String? {
        try secret(account: account.rawValue)
    }

    func setAccountSecret(_ value: String, for account: SubtitleCredentialAccount) throws {
        try setSecret(value, account: account.rawValue)
    }

    func removeAccountSecret(_ account: SubtitleCredentialAccount) throws {
        try removeSecret(account: account.rawValue)
    }

    /// Removes every subtitle provider key and sign-in. First-run setup and wipe restores call this to clear local secrets.
    func removeAllKeys() throws {
        for provider in SubtitleProviderID.allCases {
            try removeKey(for: provider)
        }
        for account in SubtitleCredentialAccount.allCases {
            try removeAccountSecret(account)
        }
    }

    private func secret(account: String) throws -> String? {
        let (status, data) = client.copyTokenData(service: service, account: account)
        switch status {
        case errSecSuccess:
            guard let data, !data.isEmpty, let value = String(bytes: data, encoding: .utf8), !value.isEmpty else {
                throw SubtitleCredentialStoreError.invalidData
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw Self.error(for: status, operation: .read)
        }
    }

    private func setSecret(_ value: String, account: String) throws {
        guard !value.isEmpty else {
            throw SubtitleCredentialStoreError.invalidData
        }
        let data = Data(value.utf8)
        let updateStatus = client.updateTokenData(data, service: service, account: account)
        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            try add(data, value: value, account: account)
        default:
            throw Self.error(for: updateStatus, operation: .update)
        }
        credentialEpoch = UUID()
    }

    private func removeSecret(account: String) throws {
        let status = client.deleteTokenData(service: service, account: account)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.error(for: status, operation: .delete)
        }
        credentialEpoch = UUID()
    }

    private func add(_ data: Data, value: String, account: String) throws {
        let addStatus = client.addTokenData(data, service: service, account: account)
        switch addStatus {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            if try secret(account: account) == value {
                return
            }
            let status = client.updateTokenData(data, service: service, account: account)
            guard status == errSecSuccess else {
                throw Self.error(for: status, operation: .update)
            }
        default:
            throw Self.error(for: addStatus, operation: .add)
        }
    }

    private static func error(for status: OSStatus, operation: SubtitleCredentialOperation) -> SubtitleCredentialStoreError {
        switch status {
        case errSecInteractionNotAllowed, errSecNotAvailable:
            .protectedDataUnavailable(status)
        case errSecAuthFailed, errSecUserCanceled:
            .accessDenied(status)
        case errSecMissingEntitlement, errSecParam:
            .configuration(status)
        default:
            .unexpected(operation: operation, status: status)
        }
    }
}

extension SubtitleCredentialStore: SubtitleCredentialSource {
    /// Returns the stored key for a provider, or nil when none is stored or the Keychain read fails.
    /// Failures are not surfaced here, and the key is never logged.
    func credential(for provider: SubtitleProviderID) async -> SubtitleCredential? {
        guard let secret = try? key(for: provider) else {
            return nil
        }
        return SubtitleCredential(provider: provider, secret: secret)
    }
}
