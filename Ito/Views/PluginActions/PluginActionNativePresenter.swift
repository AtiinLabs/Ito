import Combine
import SwiftUI
import UniformTypeIdentifiers
import ito_runner

/// The one composition-owned native presentation bridge for plugin actions. It presents exactly one
/// modal at a time; scope expiry and cancellation resume the awaiting call and dismiss the modal, and
/// the next presentation waits for a sheet's dismissal to finish before it chains.
/// Attach `.pluginActionPresentationRoot(presenter:)` once at the app's root.
@MainActor
final class PluginActionNativePresenter: ObservableObject, PluginActionPresenter {
    struct InputsRequest: Identifiable {
        let id = UUID()
        let action: ActionDescriptor
        let scope: PluginActionPresentationScope
        let complete: @MainActor (Result<PluginActionInputSubmission, Error>) -> Void
    }

    struct OAuthPrompt: Identifiable {
        let id = UUID()
        let request: OAuthRequest
        let scope: PluginActionPresentationScope
        let complete: @MainActor (Result<SecretValue, Error>) -> Void
    }

    struct SharePrompt: Identifiable {
        let id = UUID()
        let url: URL
        let scope: PluginActionPresentationScope
        let complete: @MainActor (Result<Bool, Error>) -> Void
    }

    struct ConfirmationPrompt: Identifiable {
        let id = UUID()
        let confirmation: Confirmation
        let risk: ActionRisk
        let scope: PluginActionPresentationScope
        let complete: @MainActor (Result<Bool, Error>) -> Void
    }

    struct FilePrompt: Identifiable {
        let id = UUID()
        let selection: FileSelection
        let scope: PluginActionPresentationScope
        let complete: @MainActor (Result<PluginActionSelectedDocument, Error>) -> Void
    }

    enum Sheet: Identifiable {
        case inputs(InputsRequest)
        case oauth(OAuthPrompt)
        case share(SharePrompt)

        var id: UUID {
            switch self {
            case .inputs(let request): return request.id
            case .oauth(let prompt): return prompt.id
            case .share(let prompt): return prompt.id
            }
        }
    }

    private struct Active {
        let token: UUID
        let invocationID: UUID
        let watchdog: Task<Void, Never>
        let usesSheet: Bool
        let cancel: @MainActor () -> Void
        let expire: @MainActor () -> Void
    }

    @Published private(set) var sheet: Sheet?
    @Published private(set) var confirmation: ConfirmationPrompt?
    @Published private(set) var filePrompt: FilePrompt?

    private var active: Active?
    private var dismissingSheet = false
    private var dismissWaiters: [(invocationID: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    // MARK: PluginActionPresenter

    func collectInputs(for action: ActionDescriptor, scope: PluginActionPresentationScope) async throws -> PluginActionInputSubmission {
        try await present(scope, usesSheet: true, cancelled: .failure(PluginActionFailure.cancelled)) { complete in
            sheet = .inputs(InputsRequest(action: action, scope: scope, complete: complete))
        }
    }

    func confirm(action: ActionDescriptor, scope: PluginActionPresentationScope) async throws -> Bool {
        let confirmation = action.confirm ?? Confirmation(
            title: action.title,
            message: String(localized: "This changes the server's state.", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
            confirmLabel: action.title)
        return try await confirm(step: confirmation, risk: action.risk, scope: scope)
    }

    func confirm(step: Confirmation, risk: ActionRisk, scope: PluginActionPresentationScope) async throws -> Bool {
        try await present(scope, usesSheet: false, cancelled: .success(false)) { complete in
            confirmation = ConfirmationPrompt(confirmation: step, risk: risk, scope: scope, complete: complete)
        }
    }

    func pickFile(selection: FileSelection, scope: PluginActionPresentationScope) async throws -> PluginActionSelectedDocument {
        try await present(scope, usesSheet: false, cancelled: .failure(PluginActionFailure.cancelled)) { complete in
            filePrompt = FilePrompt(selection: selection, scope: scope, complete: complete)
        }
    }

    /// Returns only after the system share activity actually finishes. `true` means the activity
    /// reported completion, never a durable backup or a server restore.
    func shareFile(at url: URL, scope: PluginActionPresentationScope) async throws -> Bool {
        try await present(scope, usesSheet: true, cancelled: .success(false)) { complete in
            sheet = .share(SharePrompt(url: url, scope: scope, complete: complete))
        }
    }

    func authorize(request: OAuthRequest, scope: PluginActionPresentationScope) async throws -> SecretValue {
        try await present(scope, usesSheet: true, cancelled: .failure(PluginActionFailure.cancelled)) { complete in
            sheet = .oauth(OAuthPrompt(request: request, scope: scope, complete: complete))
        }
    }

    func cancel(invocationID: UUID) {
        if active?.invocationID == invocationID { active?.cancel() }
        let released = dismissWaiters.filter { $0.invocationID == invocationID }
        dismissWaiters.removeAll { $0.invocationID == invocationID }
        released.forEach { $0.continuation.resume() }
    }

    // MARK: Root modifier hooks

    /// SwiftUI cleared the sheet item itself (system dismissal).
    func sheetClearedBySystem() { sheet = nil }

    func sheetDismissed() {
        dismissingSheet = false
        let waiters = dismissWaiters
        dismissWaiters = []
        waiters.forEach { $0.continuation.resume() }
        if let active, active.usesSheet, sheet == nil { active.cancel() }
    }

    /// Dialog buttons run before or after the dismissal flag flips; hop once so a choice always wins.
    func confirmationDismissed() {
        guard let id = confirmation?.id else { return }
        Task { [weak self] in
            guard let self, self.confirmation?.id == id else { return }
            self.active?.cancel()
        }
    }

    func filePickerDismissed() {
        guard let id = filePrompt?.id else { return }
        Task { [weak self] in
            guard let self, self.filePrompt?.id == id else { return }
            self.active?.cancel()
        }
    }

    // MARK: Internals

    private func present<T: Sendable>(_ scope: PluginActionPresentationScope, usesSheet: Bool, cancelled: Result<T, Error>,
                                      show: @MainActor (_ complete: @escaping @MainActor (Result<T, Error>) -> Void) -> Void) async throws -> T {
        await waitForDismissal(invocationID: scope.invocationID)
        guard !Task.isCancelled else { throw PluginActionFailure.cancelled }
        guard active == nil else { throw PluginActionFailure.busy }
        let remaining = scope.deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw PluginActionFailure.expired }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let finish: @MainActor (Result<T, Error>) -> Void = { [weak self] result in
                    guard let self, self.active?.token == token else { return }
                    self.retire()
                    continuation.resume(with: result)
                }
                let watchdog = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.expire(token: token)
                }
                active = Active(token: token, invocationID: scope.invocationID, watchdog: watchdog, usesSheet: usesSheet,
                                cancel: { finish(cancelled) },
                                expire: { finish(.failure(PluginActionFailure.expired)) })
                show(finish)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.active?.token == token else { return }
                self.active?.cancel()
            }
        }
    }

    private func waitForDismissal(invocationID: UUID) async {
        guard dismissingSheet else { return }
        await withCheckedContinuation { continuation in
            dismissWaiters.append((invocationID, continuation))
        }
    }

    private func expire(token: UUID) {
        guard active?.token == token else { return }
        active?.expire()
    }

    private func retire() {
        active?.watchdog.cancel()
        active = nil
        if sheet != nil { dismissingSheet = true }
        sheet = nil
        confirmation = nil
        filePrompt = nil
    }
}

struct PluginActionPresentationRoot: ViewModifier {
    @ObservedObject var presenter: PluginActionNativePresenter

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { presenter.sheet },
                                 set: { if $0 == nil { presenter.sheetClearedBySystem() } }),
                   onDismiss: { presenter.sheetDismissed() }) { sheet in
                switch sheet {
                case .inputs(let request): PluginActionInputForm(request: request)
                case .oauth(let prompt): PluginActionOAuthForm(prompt: prompt)
                case .share(let prompt): PluginActionShareSheet(prompt: prompt)
                }
            }
            .confirmationDialog(
                Text(verbatim: presenter.confirmation?.confirmation.title ?? ""),
                isPresented: Binding(get: { presenter.confirmation != nil },
                                     set: { if !$0 { presenter.confirmationDismissed() } }),
                titleVisibility: .visible) {
                    if let prompt = presenter.confirmation {
                        Button(prompt.confirmation.confirmLabel, role: prompt.risk == .safe ? nil : .destructive) {
                            prompt.complete(.success(true))
                        }
                        Button("Cancel", role: .cancel) { prompt.complete(.success(false)) }
                    }
                } message: {
                    Text(verbatim: presenter.confirmation?.confirmation.message ?? "")
                }
            .fileImporter(
                isPresented: Binding(get: { presenter.filePrompt != nil },
                                     set: { if !$0 { presenter.filePickerDismissed() } }),
                allowedContentTypes: Self.contentTypes(for: presenter.filePrompt?.selection)) { result in
                    guard let prompt = presenter.filePrompt else { return }
                    switch result {
                    case .success(let url):
                        prompt.complete(.success(PluginActionSelectedDocument(
                            url: url, mediaType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType)))
                    case .failure(let error):
                        let cancelled = (error as? CocoaError)?.code == .userCancelled
                        prompt.complete(.failure(cancelled ? PluginActionFailure.cancelled : PluginActionFailure.unavailable))
                    }
                }
    }

    private static func contentTypes(for selection: FileSelection?) -> [UTType] {
        guard let selection else { return [.data] }
        let types = selection.extensions.compactMap { UTType(filenameExtension: $0) }
            + selection.mediaTypes.compactMap { UTType(mimeType: $0) }
        return types.isEmpty ? [.data] : types
    }
}

extension View {
    /// Attach once at the app root. Never attach per screen: one presenter hosts every plugin action.
    func pluginActionPresentationRoot(presenter: PluginActionNativePresenter) -> some View {
        modifier(PluginActionPresentationRoot(presenter: presenter))
    }
}
