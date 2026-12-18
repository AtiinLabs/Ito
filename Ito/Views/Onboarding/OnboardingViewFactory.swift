import SwiftUI

extension AppViewFactory {
    /// The existing backup restore, without its Export section, for the Welcome step's Restore from Backup.
    func makeOnboardingRestoreView() -> BackupSettingsView {
        BackupSettingsView(
            viewModel: makeBackupSettingsViewModel(),
            makeMigrationReportViewModel: { makeMigrationReportViewModel(report: $0) },
            layout: .restoreOnly
        )
    }
}
