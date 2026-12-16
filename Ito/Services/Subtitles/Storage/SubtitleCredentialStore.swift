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
        let (status, data) = client.copyTokenData(service: service, account: provider.rawValue)
        switch status {
        case errSecSuccess:
            guard let data, !data.isEmpty, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
                throw SubtitleCredentialStoreError.invalidData
            }
            return key
        case errSecItemNotFound:
            return nil
        default:
            throw Self.error(for: status, operation: .read)
        }
    }

    func setKey(_ key: String, for provider: SubtitleProviderID) throws {
        guard !key.isEmpty else {
            throw SubtitleCredentialStoreError.invalidData
        }
        let data = Data(key.utf8)
        let updateStatus = client.updateTokenData(data, service: service, account: provider.rawValue)
        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            try add(data, key: key, provider: provider)
        default:
            throw Self.error(for: updateStatus, operation: .update)
        }
        credentialEpoch = UUID()
    }

    func removeKey(for provider: SubtitleProviderID) throws {
        let status = client.deleteTokenData(service: service, account: provider.rawValue)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.error(for: status, operation: .delete)
        }
        credentialEpoch = UUID()
    }

    /// Removes every subtitle provider key. First-run setup and wipe restores call this to clear local secrets.
    func removeAllKeys() throws {
        for provider in SubtitleProviderID.allCases {
            try removeKey(for: provider)
        }
    }

    private func add(_ data: Data, key: String, provider: SubtitleProviderID) throws {
        let addStatus = client.addTokenData(data, service: service, account: provider.rawValue)
        switch addStatus {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            if try self.key(for: provider) == key {
                return
            }
            let status = client.updateTokenData(data, service: service, account: provider.rawValue)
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
