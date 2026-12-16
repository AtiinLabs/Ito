import Combine
import Foundation

/// Keychain seam for subtitle provider keys. `SubtitleCredentialStore` conforms.
protocol SubtitleProviderKeyStoring: Sendable {
    func key(for provider: SubtitleProviderID) async throws -> String?
    func setKey(_ key: String, for provider: SubtitleProviderID) async throws
    func removeKey(for provider: SubtitleProviderID) async throws
}

extension SubtitleCredentialStore: SubtitleProviderKeyStoring {}

/// Drives the key entry screen for one subtitle provider. Keys are never logged or published back.
@MainActor
final class SubtitleProviderAccountViewModel: ObservableObject {
    enum Failure: Equatable {
        case keychainUnavailable
        case saveFailed
        case removeFailed
    }

    let provider: SubtitleProviderID
    @Published private(set) var isConnected = false
    @Published private(set) var isBusy = false
    @Published private(set) var failure: Failure?
    @Published var keyDraft = ""

    private let keys: any SubtitleProviderKeyStoring

    init(provider: SubtitleProviderID, keys: any SubtitleProviderKeyStoring) {
        self.provider = provider
        self.keys = keys
    }

    /// Product name. Provider names are not translated.
    var displayName: String {
        switch provider {
        case .jimaku: return "Jimaku"
        case .subdl: return "SubDL"
        case .opensubtitles: return "OpenSubtitles"
        }
    }

    func load() async {
        do {
            isConnected = try await keys.key(for: provider) != nil
            failure = nil
        } catch {
            failure = .keychainUnavailable
        }
    }

    func save() async {
        let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await keys.setKey(trimmed, for: provider)
            keyDraft = ""
            isConnected = true
            failure = nil
        } catch {
            failure = .saveFailed
        }
    }

    func remove() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await keys.removeKey(for: provider)
            isConnected = false
            failure = nil
        } catch {
            failure = .removeFailed
        }
    }
}
