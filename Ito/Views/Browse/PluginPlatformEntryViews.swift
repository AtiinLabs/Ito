import SwiftUI
import UIKit
import ito_runner

/// The 1.9 screens a source offers, composed from the runtime's one plugin platform.
@MainActor
struct PluginPlatformViews {
    let platform: PluginPlatformServices

    func offers(pluginID: String) -> PluginPlatformOffers {
        platform.offers(pluginID: pluginID)
    }

    func consentSheet(pluginID: String, onFinished: @escaping () -> Void) -> PluginOriginConsentView {
        let platform = platform
        return PluginOriginConsentView(
            model: PluginOriginConsentViewModel(pluginID: pluginID, authority: platform.siteAuthority),
            onFinished: {
                Task { await platform.warmSync(pluginIDs: [pluginID]) }
                onFinished()
            }
        )
    }

    func syncSettingsSheet(pluginID: String, pluginName: String) -> PluginSyncSettingsHost {
        PluginSyncSettingsHost(platform: platform, pluginID: pluginID, pluginName: pluginName)
    }

    /// - Parameter isPresented: the push binding; the session ends when it turns false, not on a deeper push.
    func managementScreen(pluginID: String, isPresented: Binding<Bool>) -> PluginManagementHost {
        PluginManagementHost(platform: platform, pluginID: pluginID, isPresented: isPresented)
    }
}

extension AppViewFactory {
    /// The 1.9 source screens; nil in scopes composed without a plugin platform.
    var platformViews: PluginPlatformViews? {
        platform.map(PluginPlatformViews.init(platform:))
    }
}

/// Reads the plugin's advertised sync support for the current server, then shows the sync settings.
/// Without consent or sync support it says so; it never shows a topic as available on a guess.
struct PluginSyncSettingsHost: View {
    let platform: PluginPlatformServices
    let pluginID: String
    let pluginName: String
    @State private var support: PluginSyncSupport?
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Group {
                if let support {
                    PluginSyncSettingsView(model: PluginSyncSettingsViewModel(
                        pluginID: pluginID,
                        pluginName: pluginName,
                        supportedOutbound: support.outbound,
                        supportedInbound: support.inbound,
                        authority: platform.siteAuthority,
                        store: platform.syncStore,
                        services: platform.syncService,
                        mappings: platform.mappingStore,
                        localCategories: platform.library,
                        runManualSync: { [service = platform.syncService] in
                            _ = try await service.manualSync(pluginID: $0)
                        }
                    ))
                } else if loaded {
                    Text(
                        "Connect this source to its server before choosing what to sync.",
                        comment: "Shown in sync settings when the source has no approved server connection or does not support sync."
                    )
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                    .padding()
                } else {
                    ProgressView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task {
            support = await platform.syncSupport(pluginID: pluginID)
            loaded = true
        }
    }
}

/// Owns one management session for as long as the screen is pushed.
struct PluginManagementHost: View {
    @StateObject private var viewModel: PluginManagementViewModel
    @Binding var isPresented: Bool

    init(platform: PluginPlatformServices, pluginID: String, isPresented: Binding<Bool>) {
        _isPresented = isPresented
        // The autoclosure runs once per screen, so the binding and account label are read once, not per parent update.
        _viewModel = StateObject(wrappedValue: Self.makeViewModel(platform: platform, pluginID: pluginID))
    }

    private static func makeViewModel(platform: PluginPlatformServices, pluginID: String) -> PluginManagementViewModel {
        let header = (try? platform.siteAuthority.captureBinding(pluginID: pluginID, use: .pages)).map {
            PluginManagementServerHeader(
                address: $0.base.url.absoluteString,
                account: platform.siteAuthority.accountLabel(pluginID: pluginID)
            )
        }
        return PluginManagementViewModel(
            session: PluginManagementSession(pluginID: pluginID, loader: platform.managementLoader),
            actions: platform.actions,
            browser: .system(pluginID: pluginID, resolver: platform.serverLinks) { url in
                UIApplication.shared.open(url)
            },
            header: header
        )
    }

    var body: some View {
        PluginManagementView(viewModel: viewModel)
            .onChange(of: isPresented) { presented in
                if !presented { viewModel.end() }
            }
            // A pop can remove this view in the same update that clears the binding, before onChange runs. A deeper
            // push also makes it disappear, but leaves the binding set.
            .onDisappear {
                if !isPresented { viewModel.end() }
            }
    }
}
