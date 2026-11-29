import Foundation
import GRDB
@testable import Ito

final class TestDatabase {
    let dbPool: DatabasePool
    let databaseURL: URL

    private let directoryURL: URL

    /// Every test database starts as a copy of one migrated template: running all migrations
    /// for each test dominated the suite's time.
    private static let template = Result { try makeTemplate() }

    init() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("ItoTests-\(UUID().uuidString)", isDirectory: true)
        let databaseURL = directoryURL.appendingPathComponent("ItoLibrary.sqlite")

        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        do {
            try fileManager.copyItem(at: Self.template.get(), to: databaseURL)
            let dbPool = try DatabasePool(path: databaseURL.path)

            self.directoryURL = directoryURL
            self.databaseURL = databaseURL
            self.dbPool = dbPool
        } catch {
            try? fileManager.removeItem(at: directoryURL)
            throw error
        }
    }

    /// Migrates a rollback-journal database: it is one self-contained file, so a copy is complete.
    /// Opening a copy as a `DatabasePool` switches it to WAL, as a fresh pool would be.
    private static func makeTemplate() throws -> URL {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ItoTests-template-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let templateURL = directoryURL.appendingPathComponent("ItoLibrary.sqlite")
        let queue = try DatabaseQueue(path: templateURL.path)
        try AppDatabase.makeMigrator().migrate(queue)
        try queue.close()
        return templateURL
    }

    deinit {
        cleanup()
    }

    func cleanup() {
        try? dbPool.close()
        try? FileManager.default.removeItem(at: directoryURL)
    }
}
