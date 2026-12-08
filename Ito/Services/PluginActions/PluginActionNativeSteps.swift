import Foundation
import ito_runner

@MainActor final class PluginActionNativeSteps {
    private let presenter: any PluginActionPresenter
    private let files: PluginActionFileStore
    private let transfer: PluginActionTransfer
    private let site: PluginSiteAuthority
    private let now: @Sendable () -> TimeInterval

    init(presenter: any PluginActionPresenter, files: PluginActionFileStore, transfer: PluginActionTransfer,
         site: PluginSiteAuthority, now: @escaping @Sendable () -> TimeInterval) {
        self.presenter = presenter
        self.files = files
        self.transfer = transfer
        self.site = site
        self.now = now
    }

    func cancel(invocation: PluginActionInvocation) {
        invocation.retire()
        presenter.cancel(invocationID: invocation.id)
    }

    func collect(action: ActionDescriptor, invocation: PluginActionInvocation,
                 check: @escaping @Sendable () throws -> Void) async throws -> [String: InputValue] {
        let submission = try await present(invocation: invocation, check: check) { scope in
            try await self.presenter.collectInputs(for: action, scope: scope)
        }
        var values = submission.values
        for id in submission.fileInputIDs {
            guard values[id] == nil,
                  let offered = action.inputs.first(where: { input in
                      if case .file(let candidate, _, _) = input { return candidate == id }
                      return false
                  }), case .file(_, _, let selection) = offered else { throw PluginActionFailure.invalidInput }
            values[id] = .file(file: try await pick(selection: selection, invocation: invocation, check: check))
        }
        try PluginActionValidation.inputs(values, offered: action.inputs) { file, selection in
            try self.files.validate(file, selection: selection, invocation: invocation.id)
        }
        return values
    }

    func confirm(action: ActionDescriptor, invocation: PluginActionInvocation,
                 check: @escaping @Sendable () throws -> Void) async throws {
        guard action.risk != .unknown else { throw PluginActionFailure.policyDenied }
        if action.risk != .safe || action.confirm != nil {
            guard try await present(invocation: invocation, check: check, operation: { scope in
                try await self.presenter.confirm(action: action, scope: scope)
            }) else { throw PluginActionFailure.cancelled }
        }
    }

    func execute(_ step: HostStep, invocation: PluginActionInvocation, authority: NetworkRequestAuthority,
                 check: @escaping @Sendable () throws -> Void) async throws -> HostStepResult {
        try check()
        switch step {
        case .pickFile(let selection):
            return .filePicked(file: try await pick(selection: selection, invocation: invocation, check: check))
        case .download(let request, _, let maximum):
            return try await transfer.download(request, maximum: maximum, invocation: invocation.id,
                binding: invocation.binding, site: site, authority: authority, evidence: invocation.evidence,
                admit: { try invocation.admitDispatch($0) }, check: check)
        case .multipartUpload(let request, let fields, let file):
            return try await transfer.upload(request, fields: fields, file: file, invocation: invocation.id,
                binding: invocation.binding, site: site, authority: authority, evidence: invocation.evidence,
                admit: { try invocation.admitDispatch($0) }, check: check)
        case .shareFile(let handle):
            let url = try files.resolve(handle: handle, invocation: invocation.id)
            guard try await present(invocation: invocation, check: check, operation: { scope in
                try await self.presenter.shareFile(at: url, scope: scope)
            }) else { throw PluginActionFailure.cancelled }
            return .shared
        case .oauth(let request):
            guard let authorizationURL = URL(string: request.authorizationUrl.exposeSecret()),
                  authorizationURL.scheme == "https", authorizationURL.user == nil, authorizationURL.password == nil,
                  request.callback != .unknown else { throw PluginActionFailure.policyDenied }
            let callback = try await present(invocation: invocation, check: check) { scope in
                try await self.presenter.authorize(request: request, scope: scope)
            }
            return .oauthCallback(callbackUrl: try PluginActionValidation.callback(callback, request: request))
        case .confirm(let confirmation, let risk):
            guard risk != .unknown,
                  try await present(invocation: invocation, check: check, operation: { scope in
                      try await self.presenter.confirm(step: confirmation, risk: risk, scope: scope)
                  }) else { throw PluginActionFailure.cancelled }
            return .confirmed
        case .unknown: throw PluginActionFailure.policyDenied
        }
    }

    private func pick(selection: FileSelection, invocation: PluginActionInvocation,
                      check: @escaping @Sendable () throws -> Void) async throws -> ActionFile {
        let lowered = FileSelection(extensions: selection.extensions, mediaTypes: selection.mediaTypes,
                                    maxBytes: min(selection.maxBytes, PluginActionFileStore.maximumFileBytes))
        let document = try await present(invocation: invocation, check: check) { scope in
            try await self.presenter.pickFile(selection: lowered, scope: scope)
        }
        let files = files
        let task = Task.detached(priority: .utility) {
            try files.snapshot(original: document.url, mediaType: document.mediaType, selection: lowered,
                               invocation: invocation.id, check: check)
        }
        let registration = invocation.register { task.cancel() }
        defer { invocation.unregister(registration) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func present<Value>(invocation: PluginActionInvocation, check: @escaping @Sendable () throws -> Void,
                                operation: (PluginActionPresentationScope) async throws -> Value) async throws -> Value {
        try check()
        let deadline = min(invocation.expires, now() + 10 * 60)
        let scope = PluginActionPresentationScope(invocationID: invocation.id, deadline: deadline,
                                                  approvedBaseURL: try site.approvedBaseURL(for: invocation.binding))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + max(0, deadline - now()))
        timer.setEventHandler { [weak presenter] in
            invocation.retire(.expired)
            Task { @MainActor in presenter?.cancel(invocationID: invocation.id) }
        }
        timer.resume()
        defer { timer.cancel() }
        let value = try await operation(scope)
        guard now() < deadline else { throw PluginActionFailure.expired }
        try check()
        return value
    }
}
