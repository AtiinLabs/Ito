import Foundation
import Testing
@testable import Ito

struct PluginScriptFilesTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginScriptFilesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func eachPluginGetsItsOwnDirectoryExcludedFromBackup() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let comix = try #require(PluginScriptFiles.directory(for: "com.kunihir0.comix", root: root))
        let other = try #require(PluginScriptFiles.directory(for: "com.kunihir0.mangafire", root: root))

        #expect(comix != other)
        #expect(comix.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: comix.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test(arguments: ["", ".", "..", "../escape", "a/b", "com.example/..", "naïve"])
    func idsThatCouldLeaveTheRootGetNoDirectory(_ pluginID: String) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(PluginScriptFiles.directory(for: pluginID, root: root) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func removingAPluginDeletesOnlyItsFiles() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = try #require(PluginScriptFiles.directory(for: "com.example.removed", root: root))
        let kept = try #require(PluginScriptFiles.directory(for: "com.example.kept", root: root))
        try Data("x".utf8).write(to: removed.appendingPathComponent("cache.json"))
        try Data("y".utf8).write(to: kept.appendingPathComponent("cache.json"))

        PluginScriptFiles.remove(pluginID: "com.example.removed", root: root)
        PluginScriptFiles.remove(pluginID: "..", root: root)

        #expect(!FileManager.default.fileExists(atPath: removed.path))
        #expect(FileManager.default.fileExists(atPath: kept.appendingPathComponent("cache.json").path))
    }

    @Test func removingAPluginDeletesDirectoriesItsScriptsLockedUp() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try #require(PluginScriptFiles.directory(for: "com.example.locked", root: root))
        let outer = directory.appendingPathComponent("outer", isDirectory: true)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: inner.appendingPathComponent("cache.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: inner.path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: outer.path)

        PluginScriptFiles.remove(pluginID: "com.example.locked", root: root)

        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
