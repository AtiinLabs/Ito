import SwiftUI

/// The Installed step: the plugin that was installed and what to do next.
struct InstalledStepView: View {
    @ObservedObject var model: OnboardingFlowModel
    let layout: OnboardingLayout
    let isWide: Bool

    var body: some View {
        if let package = model.installedPackage {
            OnboardingStepScaffold(layout: layout) {
                content(for: package)
            } primary: {
                OnboardingPrimaryButton(action: model.setUpInstalledPlugin) {
                    Text("Set Up \(package.name)", comment: "Button that opens the settings of the plugin that was just installed. The placeholder is the plugin's name.")
                }
                .accessibilityIdentifier("onboarding-set-up")
            } secondary: {
                OnboardingSecondaryButton(action: model.startUsingIto) {
                    Text("Start Using Ito", comment: "Button that ends first-run setup and opens the app.")
                }
                .accessibilityIdentifier("onboarding-start-using")
            } footnote: {
                EmptyView()
            }
        }
    }

    private func content(for package: RepoPackage) -> some View {
        VStack(spacing: 16) {
            ZStack(alignment: .bottomTrailing) {
                RepoPackageIconView(package: package, repositoryURL: OnboardingFlowModel.repositoryURL, size: 88)
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(Color.accentColor, Color(.systemBackground))
                    .background(Circle().fill(Color(.systemBackground)))
                    .offset(x: 8, y: 8)
            }
            .accessibilityHidden(true)
            .padding(.top, isWide ? 0 : 56)

            Text("\(package.name) Is Installed", comment: "Title shown after a plugin was installed during first-run setup. The placeholder is the plugin's name.")
                .font(Font.title.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            detail(for: package)
                .font(isWide ? .subheadline : .body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    private func detail(for package: RepoPackage) -> Text {
        if isWide {
            return Text("Next, add your server’s address and sign-in details, or do it later from Source settings.")
        }
        return Text("Next, add your server’s address and sign-in details. You can also do this later from Source settings in \(package.name)’s menu.")
    }
}
