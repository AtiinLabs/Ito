import SwiftUI

struct BackupRestoreReportView: View {
    let report: BackupRestoreReport
    let onAcknowledge: () -> Void

    var body: some View {
        NavigationView {
            List {
                Section("Restore") {
                    valueRow(
                        "Mode",
                        report.mode == .wipe ? String(localized: "Wipe and replace", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : String(localized: "Merge", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    )
                }

                totalsSection

                Section("Components") {
                    ForEach(report.outcomes, id: \.component) { outcome in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(outcome.component.displayName)
                                .font(.headline)
                            Text(outcome.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }

                if !report.preflightWarnings.isEmpty {
                    Section("Warnings") {
                        ForEach(
                            Array(report.preflightWarnings.enumerated()),
                            id: \.offset
                        ) { _, warning in
                            Text(warning.reason.userMessage)
                                .font(.caption)
                        }
                    }
                }

                if let migrationReport = report.migrationReport {
                    Section("Migration details") {
                        NavigationLink(
                            destination:
                            MigrationReportView.readOnly(report: migrationReport)
                        ) {
                            Text("Unmatched Sources")
                        }
                    }
                }
            }
            .navigationTitle("Restore Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Acknowledge", action: onAcknowledge)
                        .font(.headline)
                }
            }
        }
    }

    private var totalsSection: some View {
        let totals = report.totals
        return Section("Totals") {
            valueRow("Inserted", "\(totals.inserted)")
            valueRow("Replaced", "\(totals.replaced)")
            valueRow("Preserved local", "\(totals.preservedLocal)")
            valueRow("Skipped", "\(totals.skipped)")
            valueRow("Unresolved", "\(totals.unresolved)")
            valueRow("Dependency repaired", "\(totals.dependencyRepaired)")
        }
    }

    private func valueRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

extension BackupComponent {
    var displayName: String {
        switch self {
        case .libraryCore: String(localized: "Library", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Backup component name for library entries")
        case .readingHistory: String(localized: "Reading history", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .sourceMappings: String(localized: "Source mappings", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .scalarAppPreferences: String(localized: "App preferences", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .readProgressAndResume: String(localized: "Read progress and resume", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .trackerLinks: String(localized: "Tracker links", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .updateBadges: String(localized: "Update badges", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .repositories: String(localized: "Repositories", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .userImporterAliases: String(localized: "Importer aliases", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .pluginIdentityAndAliases: String(localized: "Plugin identities", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .pluginSettings: String(localized: "Plugin settings", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .chapterBookmarks: String(
            localized: "Chapter bookmarks",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Backup component for saved chapter bookmarks"
        )
        case .pluginSyncConfiguration: String(
            localized: "Source sync preferences",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Backup component for sync choices and category mappings, not permission to sync"
        )
        case .legacyUnscopedMediaState: String(localized: "Unresolved legacy media", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .savedLibraryThumbnails: String(localized: "Saved cover thumbnails", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .downloadPresets: String(
            localized: "Download presets",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Backup restore report: the component holding the user's custom download presets."
        )
        case .automaticDownloadRules: String(
            localized: "Automatic download rules",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Backup restore report: the component holding automatic download rules, restored paused."
        )
        case .subtitleSeriesChoices: String(
            localized: "Subtitle series choices",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Backup restore report: subtitle series picks and per-series delays."
        )
        case .legacyStateArchive: String(localized: "Legacy archive", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

private extension ComponentOutcome {
    var summary: String {
        [
            String(localized: "inserted \(inserted)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
            String(localized: "replaced \(replaced)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
            String(localized: "preserved \(preservedLocal)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
            String(localized: "skipped \(skipped)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
            String(localized: "unresolved \(unresolved)", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
            String(localized: "repaired \(dependencyRepaired)", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        ].joined(separator: " · ")
    }
}
