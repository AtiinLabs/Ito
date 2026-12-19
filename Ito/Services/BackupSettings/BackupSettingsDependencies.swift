import Combine
import Foundation

struct BackupSettingsManagerSnapshot: Equatable {
    let isExporting: Bool
    let isRestoring: Bool
    let lastRestoreReport: BackupRestoreReport?
    let committedRefreshPendingOperationId: String?
}

@MainActor
protocol BackupSettingsServing: AnyObject {
    var backupSettingsSnapshot: BackupSettingsManagerSnapshot { get }
    var backupSettingsSnapshotPublisher: AnyPublisher<BackupSettingsManagerSnapshot, Never> { get }
    /// What the export `createBackupFile()` just returned left out; read right after it returns.
    var lastExportReport: BackupExportReport? { get }

    func createBackupFile() async throws -> URL
    func analyzeMerge(from url: URL) async throws -> [MergeConflict]
    func restoreBackup(
        from url: URL,
        mode: BackupRestoreMode,
        resolvedConflicts: [String: ConflictResolution]
    ) async throws -> BackupRestoreReport
    func retryCommittedRefresh() async throws
    func acknowledgeRestoreReport() async throws -> Bool
}

extension BackupManager: BackupSettingsServing {
    var backupSettingsSnapshot: BackupSettingsManagerSnapshot {
        BackupSettingsManagerSnapshot(
            isExporting: isExporting,
            isRestoring: isRestoring,
            lastRestoreReport: lastRestoreReport,
            committedRefreshPendingOperationId: committedRefreshPendingOperationId
        )
    }

    var backupSettingsSnapshotPublisher: AnyPublisher<BackupSettingsManagerSnapshot, Never> {
        Publishers.CombineLatest4(
            $isExporting,
            $isRestoring,
            $lastRestoreReport,
            $committedRefreshPendingOperationId
        )
        .map {
            BackupSettingsManagerSnapshot(
                isExporting: $0,
                isRestoring: $1,
                lastRestoreReport: $2,
                committedRefreshPendingOperationId: $3
            )
        }
        .eraseToAnyPublisher()
    }
}

@MainActor
struct PreparedBackupSettingsDependencies {
    let service: any BackupSettingsServing
    let claimCommittedRefreshRetry: @MainActor () -> Bool
    let releaseCommittedRefreshRetry: @MainActor () -> Void

    init(service: any BackupSettingsServing) {
        let ownership = BackupSettingsRefreshRetryOwnership()
        self.service = service
        claimCommittedRefreshRetry = { ownership.claim() }
        releaseCommittedRefreshRetry = { ownership.release() }
    }

    static func production(backupManager: BackupManager) -> Self {
        Self(service: backupManager)
    }

    static func unavailable() -> Self {
        Self(service: UnavailableBackupSettingsService())
    }
}

@MainActor
private final class BackupSettingsRefreshRetryOwnership {
    private var isClaimed = false

    func claim() -> Bool {
        guard !isClaimed else { return false }
        isClaimed = true
        return true
    }

    func release() {
        isClaimed = false
    }
}

private enum BackupSettingsDependencyUnavailableError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        String(localized: "Backup & Restore is unavailable.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }
}

@MainActor
private final class UnavailableBackupSettingsService: BackupSettingsServing {
    let lastExportReport: BackupExportReport? = nil
    let backupSettingsSnapshot = BackupSettingsManagerSnapshot(
        isExporting: false,
        isRestoring: false,
        lastRestoreReport: nil,
        committedRefreshPendingOperationId: nil
    )

    var backupSettingsSnapshotPublisher: AnyPublisher<BackupSettingsManagerSnapshot, Never> {
        Just(backupSettingsSnapshot).eraseToAnyPublisher()
    }

    func createBackupFile() async throws -> URL {
        throw BackupSettingsDependencyUnavailableError.unavailable
    }

    func analyzeMerge(from url: URL) async throws -> [MergeConflict] {
        _ = url
        throw BackupSettingsDependencyUnavailableError.unavailable
    }

    func restoreBackup(
        from url: URL,
        mode: BackupRestoreMode,
        resolvedConflicts: [String: ConflictResolution]
    ) async throws -> BackupRestoreReport {
        _ = url
        _ = mode
        _ = resolvedConflicts
        throw BackupSettingsDependencyUnavailableError.unavailable
    }

    func retryCommittedRefresh() async throws {
        throw BackupSettingsDependencyUnavailableError.unavailable
    }

    func acknowledgeRestoreReport() async throws -> Bool {
        throw BackupSettingsDependencyUnavailableError.unavailable
    }
}
