import Foundation
import Testing
import ito_runner
@testable import Ito

struct PluginActionFileTests {
    @Test func capabilityCannotCrossInvocationAndRevocationRemovesSnapshotNotOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: original) }
        try Data([1, 2, 3]).write(to: original)
        let files = try PluginActionFileStore(root: root)
        let first = UUID()
        let second = UUID()
        try files.begin(invocation: first)
        try files.begin(invocation: second)
        let snapshot = try files.snapshot(original: original, mediaType: "application/octet-stream",
            selection: .init(extensions: ["bin"], mediaTypes: [], maxBytes: 10), invocation: first, check: {})
        let snapshotURL = try files.resolve(handle: snapshot.handle, invocation: first)
        #expect(throws: PluginActionFailure.scopeChanged) { try files.resolve(handle: snapshot.handle, invocation: second) }
        #expect(throws: PluginActionFailure.scopeChanged) { try files.resolve(handle: "fabricated", invocation: first) }
        files.revoke(invocation: first)
        #expect(!FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(try Data(contentsOf: original) == Data([1, 2, 3]))
        #expect(throws: PluginActionFailure.cancelled) { try files.create(invocation: first, limit: 10, mediaType: nil) }
    }

    @Test func unknownLengthChunksCannotExceedEffectiveFileLimitOrQuota() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try PluginActionFileStore(root: root, quota: 5)
        let invocation = UUID()
        try files.begin(invocation: invocation)
        let handle = try files.create(invocation: invocation, limit: 3, mediaType: nil)
        try files.append(Data([1, 2]), handle: handle, invocation: invocation)
        #expect(throws: PluginActionFailure.sizeLimit) { try files.append(Data([3, 4]), handle: handle, invocation: invocation) }
        let file = try files.finish(handle: handle, invocation: invocation)
        #expect(file.sizeBytes == 2)
        let second = try files.create(invocation: invocation, limit: 9, mediaType: nil)
        #expect(throws: PluginActionFailure.sizeLimit) { try files.append(Data([1, 2, 3, 4]), handle: second, invocation: invocation) }
        files.revoke(invocation: invocation)
        #expect(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).isEmpty)
    }

    @Test func failedSnapshotCleansPartialAndLaunchPurgesAbandonedStaging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: original) }
        try Data(repeating: 7, count: 100).write(to: original)
        let files = try PluginActionFileStore(root: root)
        let invocation = UUID()
        try files.begin(invocation: invocation)
        #expect(throws: PluginActionFailure.sizeLimit) {
            try files.snapshot(original: original, mediaType: nil,
                selection: .init(extensions: [], mediaTypes: [], maxBytes: 20), invocation: invocation, check: {})
        }
        #expect(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).isEmpty)
        let abandoned = root.appendingPathComponent("abandoned")
        try Data([1]).write(to: abandoned)
        _ = try PluginActionFileStore(root: root)
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
    }
}
