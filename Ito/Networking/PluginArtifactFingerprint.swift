import CryptoKit
import Foundation

/// A content identity for the installed runner package, computed without loading the archive into memory.
nonisolated enum PluginArtifactFingerprint {
    static func read(at url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var digest = SHA256()
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                digest.update(data: chunk)
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}
