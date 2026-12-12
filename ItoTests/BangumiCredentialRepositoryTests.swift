import Foundation
import Security
import Testing
@testable import Ito

struct BangumiCredentialRepositoryTests {
    @Test func missingCredentialBootstrapsSignedOutWithoutNetwork() async {
        let store = FakeTrackerCredentialStore()
        let repository = BangumiCredentialRepository(store: store)

        let result = await repository.bootstrap()

        #expect(result.state == .ready)
        #expect(!result.isSignedIn)
        #expect(await store.recordedOperations() == [.read(providerID: "bangumi")])
    }

    @Test func protectedDataFailureCanBeRetried() async {
        let store = FakeTrackerCredentialStore(
            readResults: [.failure(.protectedDataUnavailable(errSecInteractionNotAllowed)), .success(nil)]
        )
        let repository = BangumiCredentialRepository(store: store)

        #expect(await repository.bootstrap().state == .retryableProtectedDataFailure)
        #expect(await repository.bootstrap().state == .ready)
    }

    @Test func malformedCredentialFailsClosedPermanently() async {
        let repository = BangumiCredentialRepository(
            store: FakeTrackerCredentialStore(initialToken: "{broken")
        )

        let result = await repository.bootstrap()

        #expect(result.state == .permanentFailure)
        #expect(!result.isSignedIn)
        #expect(await repository.bootstrap().state == .permanentFailure)
        await #expect(throws: BangumiCredentialRepository.CredentialError.invalidStoredCredential) {
            _ = try await repository.currentCredential()
        }
    }

    @Test(arguments: [
        #"{"accessToken":"synthetic","username":"reader"}"#,
        #"{"accessToken":"synthetic","remoteUserID":14}"#
    ])
    func anIncompleteSavedAccountCannotBecomeAuthenticated(_ stored: String) async {
        let repository = BangumiCredentialRepository(store: FakeTrackerCredentialStore(initialToken: stored))
        let result = await repository.bootstrap()
        #expect(result.state == .permanentFailure)
        #expect(!result.isSignedIn)
    }

    @Test func failedDurableWriteDoesNotPublishInMemorySignIn() async {
        let store = FakeTrackerCredentialStore(
            setResults: [.failure(.protectedDataUnavailable(errSecInteractionNotAllowed))]
        )
        let repository = BangumiCredentialRepository(store: store)
        let credential = BangumiCredentialRepository.Credential(
            accessToken: "secret-token", username: "reader", remoteUserID: 14
        )

        await #expect(throws: BangumiCredentialRepository.CredentialError.persistenceFailed) {
            try await repository.persist(credential)
        }
        #expect(!(await repository.hasSession))
        #expect(await store.currentToken() == nil)
        await #expect(throws: BangumiCredentialRepository.CredentialError.notSignedIn) {
            _ = try await repository.currentCredential()
        }
    }

    @Test func credentialAndIdentityPublishOnlyAfterSecureStorageSucceeds() async throws {
        let repository = BangumiCredentialRepository(store: FakeTrackerCredentialStore())
        let originalIdentity = repository.scoreIdentity.current
        let credential = BangumiCredentialRepository.Credential(
            accessToken: "secret-token", username: "reader", remoteUserID: 14
        )

        try await repository.persist(credential)

        #expect(repository.scoreIdentity.current != originalIdentity)
        #expect(try await repository.currentCredential().credential == credential)
        #expect(await repository.bootstrap().isSignedIn)
    }

    @Test func logoutRemovesCredentialBeforeClearingMemory() async throws {
        let stored = BangumiCredentialRepository.Credential(
            accessToken: "secret-token", username: "reader", remoteUserID: 14
        )
        let encoded = String(data: try JSONEncoder().encode(stored), encoding: .utf8)!
        let store = FakeTrackerCredentialStore(initialToken: encoded)
        let repository = BangumiCredentialRepository(store: store)
        _ = await repository.bootstrap()

        try await repository.logout()

        #expect(await store.currentToken() == nil)
        #expect(!(await repository.hasSession))
        #expect(await repository.bootstrap().state == .ready)
        await #expect(throws: BangumiCredentialRepository.CredentialError.notSignedIn) {
            _ = try await repository.currentCredential()
        }
    }

    @Test func failedLogoutKeepsStoredCredentialAndDoesNotClearMemory() async throws {
        let stored = BangumiCredentialRepository.Credential(
            accessToken: "secret-token", username: "reader", remoteUserID: 14
        )
        let encoded = String(data: try JSONEncoder().encode(stored), encoding: .utf8)!
        let store = FakeTrackerCredentialStore(
            initialToken: encoded,
            removeResults: [.failure(.protectedDataUnavailable(errSecInteractionNotAllowed))]
        )
        let repository = BangumiCredentialRepository(store: store)
        _ = await repository.bootstrap()

        await #expect(throws: TrackerCredentialStoreError.protectedDataUnavailable(errSecInteractionNotAllowed)) {
            try await repository.logout()
        }

        #expect(await repository.hasSession)
        #expect(try await repository.currentCredential().credential == stored)
        #expect(await store.currentToken() == encoded)
    }
}
