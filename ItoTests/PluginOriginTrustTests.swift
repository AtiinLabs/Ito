import Foundation
import Security
import Testing
@testable import Ito

struct PluginOriginTrustTests {
    @Test func selectiveRemovalPreservesOtherHostsAndRetiresTransportGeneration() throws {
        let keychain = InMemoryPluginSecretKeychain()
        let trust = PluginTrustStore(keychain: keychain)
        try trust.trust(fingerprint: "AA", host: "old.example", pluginID: "plugin")
        try trust.trust(fingerprint: "BB", host: "other.example", pluginID: "plugin")
        let generation = trust.transportGeneration(for: "plugin")
        trust.recordPending(.init(pluginID: "plugin", host: "old.example", fingerprint: "CC"))
        try trust.remove(host: "old.example", pluginID: "plugin")
        #expect(trust.pinnedFingerprint(pluginID: "plugin", host: "old.example") == nil)
        #expect(trust.pinnedFingerprint(pluginID: "plugin", host: "other.example") == "BB")
        #expect(trust.pending(pluginID: "plugin") == nil)
        #expect(trust.transportGeneration(for: "plugin") != generation)
        let reopened = PluginTrustStore(keychain: keychain)
        #expect(reopened.pinnedFingerprint(pluginID: "plugin", host: "old.example") == nil)
        #expect(reopened.pinnedFingerprint(pluginID: "plugin", host: "other.example") == "BB")
    }

    @Test func failedSelectiveWriteCannotReuseOldPinOrBeReconfirmedUntilCleanupSucceeds() throws {
        let keychain = InMemoryPluginSecretKeychain()
        let trust = PluginTrustStore(keychain: keychain)
        try trust.trust(fingerprint: "AA", host: "old.example", pluginID: "plugin")
        keychain.failingStatus = errSecInteractionNotAllowed
        #expect(throws: PluginSecretStoreError(status: errSecInteractionNotAllowed)) {
            try trust.remove(host: "old.example", pluginID: "plugin")
        }
        keychain.failingStatus = nil
        #expect(trust.pinnedFingerprint(pluginID: "plugin", host: "old.example") == nil)
        #expect(throws: PluginTrustConfirmationError.revoked) {
            try trust.trust(fingerprint: "AA", host: "old.example", pluginID: "plugin")
        }
        try trust.remove(host: "old.example", pluginID: "plugin")
        try trust.trust(fingerprint: "CC", host: "old.example", pluginID: "plugin")
        #expect(trust.pinnedFingerprint(pluginID: "plugin", host: "old.example") == "CC")
    }

    @Test func selectiveCleanupNeverUnblocksAPluginWideRevocation() throws {
        let keychain = InMemoryPluginSecretKeychain()
        let trust = PluginTrustStore(keychain: keychain)
        try trust.trust(fingerprint: "AA", host: "old.example", pluginID: "plugin")
        try trust.trust(fingerprint: "BB", host: "other.example", pluginID: "plugin")
        keychain.failingStatus = errSecInteractionNotAllowed
        #expect(throws: PluginSecretStoreError(status: errSecInteractionNotAllowed)) { try trust.removeAll(pluginID: "plugin") }
        keychain.failingStatus = nil
        try trust.remove(host: "old.example", pluginID: "plugin")
        #expect(trust.pinnedFingerprint(pluginID: "plugin", host: "other.example") == nil)
        #expect(throws: PluginTrustConfirmationError.revoked) { try trust.hasActivePins(pluginID: "plugin") }
    }
}
