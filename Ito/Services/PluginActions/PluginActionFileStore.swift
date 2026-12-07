import Foundation
import ito_runner

/// One installation-local staging owner. Composition creates it before accepting invocations.
/// Only random child paths are ever removed; selected document URLs are never retained or deleted.
nonisolated final class PluginActionFileStore: @unchecked Sendable {
    static let maximumFileBytes: UInt64 = 2 * 1_024 * 1_024 * 1_024
    private struct Record {
        let invocation: UUID
        let url: URL
        let limit: UInt64
        var size: UInt64
        var complete: Bool
        let mediaType: String?
        var writer: FileHandle?
    }
    private let lock = NSLock()

    /// Complete protection is an iOS data-protection class; macOS test hosts reject it.
    private static func protection(directory: Bool) -> [FileAttributeKey: Any] {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.complete, .posixPermissions: directory ? 0o700 : 0o600]
        #else
        return [.posixPermissions: directory ? 0o700 : 0o600]
        #endif
    }
    private let root: URL
    private let quota: UInt64
    private var records: [String: Record] = [:]
    private var active = Set<UUID>()
    private var used: UInt64 = 0

    init(root: URL, quota: UInt64 = 4 * 1_024 * 1_024 * 1_024 + 128 * 1_024) throws {
        self.root = root
        self.quota = quota
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: Self.protection(directory: true))
        // The dedicated root contains only this subsystem's abandoned snapshots.
        for child in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try manager.removeItem(at: child)
        }
        var directory = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    func begin(invocation: UUID) throws {
        try lock.withLock {
            guard active.insert(invocation).inserted else { throw PluginActionFailure.replay }
        }
    }

    func create(invocation: UUID, limit: UInt64, mediaType: String?) throws -> String {
        try lock.withLock {
            guard active.contains(invocation) else { throw PluginActionFailure.cancelled }
            let handle = UUID().uuidString + UUID().uuidString
            let url = root.appendingPathComponent(UUID().uuidString, isDirectory: false)
            guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                                 attributes: Self.protection(directory: false)) else {
                throw PluginActionFailure.diskCapacity
            }
            do {
                let writer = try FileHandle(forWritingTo: url)
                records[handle] = Record(invocation: invocation, url: url, limit: limit,
                                         size: 0, complete: false, mediaType: mediaType, writer: writer)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            return handle
        }
    }

    func append(_ bytes: Data, handle: String, invocation: UUID) throws {
        try lock.withLock {
            guard var record = records[handle], record.invocation == invocation, !record.complete,
                  active.contains(invocation) else { throw PluginActionFailure.scopeChanged }
            let count = UInt64(bytes.count)
            guard count <= record.limit - record.size, count <= quota - used else { throw PluginActionFailure.sizeLimit }
            if record.size / (1_024 * 1_024) != (record.size + count) / (1_024 * 1_024) || record.size == 0 {
                let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage
                guard let capacity, capacity >= Int64(count) + 1_024 * 1_024 else { throw PluginActionFailure.diskCapacity }
            }
            guard let writer = record.writer else { throw PluginActionFailure.scopeChanged }
            try writer.write(contentsOf: bytes)
            record.size += count
            used += count
            records[handle] = record
        }
    }

    func finish(handle: String, invocation: UUID) throws -> ActionFile {
        try lock.withLock {
            guard var record = records[handle], record.invocation == invocation,
                  active.contains(invocation), !record.complete else { throw PluginActionFailure.scopeChanged }
            try record.writer?.close()
            record.writer = nil
            record.complete = true
            records[handle] = record
            return ActionFile(handle: handle, sizeBytes: record.size, mediaType: record.mediaType)
        }
    }

    func resolve(handle: String, invocation: UUID) throws -> URL {
        try lock.withLock {
            guard let record = records[handle], record.invocation == invocation, record.complete,
                  active.contains(invocation) else { throw PluginActionFailure.scopeChanged }
            return record.url
        }
    }

    func validate(_ file: ActionFile, selection: FileSelection, invocation: UUID) throws {
        try lock.withLock {
            guard let record = records[file.handle], record.invocation == invocation, record.complete,
                  active.contains(invocation), file.sizeBytes == record.size,
                  file.mediaType == record.mediaType,
                  record.size <= min(selection.maxBytes, Self.maximumFileBytes),
                  selection.mediaTypes.isEmpty || record.mediaType.map(selection.mediaTypes.contains) == true else {
                throw PluginActionFailure.invalidInput
            }
        }
    }

    func snapshot(original: URL, mediaType: String?, selection: FileSelection, invocation: UUID,
                  check: () throws -> Void) throws -> ActionFile {
        guard selection.extensions.isEmpty || selection.extensions.contains(where: {
            $0.caseInsensitiveCompare(original.pathExtension) == .orderedSame
        }), selection.mediaTypes.isEmpty || mediaType.map(selection.mediaTypes.contains) == true else {
            throw PluginActionFailure.invalidInput
        }
        let access = original.startAccessingSecurityScopedResource()
        defer { if access { original.stopAccessingSecurityScopedResource() } }
        let input = try FileHandle(forReadingFrom: original)
        defer { try? input.close() }
        let handle = try create(invocation: invocation, limit: min(selection.maxBytes, Self.maximumFileBytes), mediaType: mediaType)
        do {
            while true {
                try check()
                guard let bytes = try input.read(upToCount: 64 * 1_024), !bytes.isEmpty else { break }
                try append(bytes, handle: handle, invocation: invocation)
            }
            try check()
            return try finish(handle: handle, invocation: invocation)
        } catch {
            remove(handle: handle, invocation: invocation)
            throw error
        }
    }

    func remove(handle: String, invocation: UUID) {
        lock.withLock {
            guard let record = records[handle], record.invocation == invocation else { return }
            try? record.writer?.close()
            do { try FileManager.default.removeItem(at: record.url) } catch { return }
            used -= record.size
            records[handle] = nil
        }
    }

    func revoke(invocation: UUID) {
        lock.withLock {
            active.remove(invocation)
            for (handle, record) in records where record.invocation == invocation {
                try? record.writer?.close()
                do { try FileManager.default.removeItem(at: record.url) } catch { continue }
                used -= record.size
                records[handle] = nil
            }
        }
    }

    /// A locked-device deletion failure retains its quota charge until the file can really be removed.
    func purgeRevokedStaging() {
        lock.withLock {
            for (handle, record) in records where !active.contains(record.invocation) {
                do { try FileManager.default.removeItem(at: record.url) } catch { continue }
                used -= record.size
                records[handle] = nil
            }
        }
    }
}
