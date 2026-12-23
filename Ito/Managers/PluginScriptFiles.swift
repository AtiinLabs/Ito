import Foundation
import os

/// The private directory each plugin's `js_runtime_v1` scripts may read and write. It is local-only
/// cache space: excluded from device backups and from Ito backups, and deleted with the plugin.
nonisolated enum PluginScriptFiles {
    static let directoryName = "PluginScriptFiles"

    /// The directory for `pluginID`, created when missing. Nil when the ID can't be a single path
    /// component or the directory can't be prepared; the plugin then runs scripts without a filesystem.
    static func directory(for pluginID: String, root: URL? = nil, fileManager: FileManager = .default) -> URL? {
        guard let base = root ?? defaultRoot(fileManager: fileManager),
              let component = safeComponent(pluginID) else { return nil }
        let url = base.appendingPathComponent(component, isDirectory: true)
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableBase = base
            try mutableBase.setResourceValues(values)
            return url
        } catch {
            return nil
        }
    }

    /// Deletes everything the plugin's scripts stored. Missing directories are not an error.
    static func remove(pluginID: String, root: URL? = nil, fileManager: FileManager = .default) {
        guard let base = root ?? defaultRoot(fileManager: fileManager),
              let component = safeComponent(pluginID) else { return }
        let url = base.appendingPathComponent(component, isDirectory: true)
        guard fileManager.fileExists(atPath: url.path) else { return }
        restoreOwnerAccess(to: url, fileManager: fileManager)
        do {
            try fileManager.removeItem(at: url)
        } catch {
            AppLogger.plugin.error("The script files of a deleted plugin could not be removed.")
        }
    }

    /// A script may have left directories it can't list or write, which would stop the removal.
    /// Removing a file needs access to its directory only, so directories alone are reopened.
    /// Symbolic links are never followed.
    private static func restoreOwnerAccess(to directory: URL, fileManager: FileManager) {
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        guard let children = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in children {
            let child = directory.appendingPathComponent(name)
            let type = (try? fileManager.attributesOfItem(atPath: child.path))?[.type] as? FileAttributeType
            if type == .typeDirectory {
                restoreOwnerAccess(to: child, fileManager: fileManager)
            }
        }
    }

    private static func defaultRoot(fileManager: FileManager) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Plugin IDs are reverse-DNS names; anything that could leave the root is refused.
    private static func safeComponent(_ pluginID: String) -> String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !pluginID.isEmpty, pluginID.count <= 255, pluginID != ".", pluginID != "..",
              pluginID.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return pluginID
    }
}
