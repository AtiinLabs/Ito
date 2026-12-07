import Foundation
import ito_runner

/// Conservative transport evidence: cancellation after resume is always unknown, never rollback.
nonisolated final class PluginActionDispatchEvidence: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    private var uncertain = false
    func dispatched() { lock.withLock { pending += 1 } }
    func finished(definitive: Bool) {
        lock.withLock { pending -= 1; uncertain = uncertain || !definitive }
    }
    var isUnknown: Bool { lock.withLock { pending > 0 || uncertain } }
}

nonisolated final class PluginActionTransfer: Sendable {
    private let files: PluginActionFileStore
    private let trust: PluginTrustStore
    private let cookies: PluginCookieJar
    private let configuration: @Sendable () -> URLSessionConfiguration

    init(files: PluginActionFileStore, trust: PluginTrustStore, cookies: PluginCookieJar,
         configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) {
        self.files = files
        self.trust = trust
        self.cookies = cookies
        self.configuration = configuration
    }

    func download(_ server: ServerRequest, maximum: UInt64, invocation: UUID,
                  binding: PluginOriginBinding, site: PluginSiteAuthority,
                  authority: NetworkRequestAuthority, evidence: PluginActionDispatchEvidence,
                  admit: @escaping @Sendable (@Sendable () -> Void) throws -> Void,
                  check: @escaping @Sendable () throws -> Void) async throws -> HostStepResult {
        let handle = try files.create(invocation: invocation,
                                      limit: min(maximum, PluginActionFileStore.maximumFileBytes), mediaType: nil)
        do {
            let request = try makeRequest(server, method: "GET", binding: binding, site: site, authority: authority, check: check)
            let delegate = PluginActionTransferDelegate(pluginID: binding.pluginID, trust: trust,
                files: files, invocation: invocation, downloadHandle: handle, evidence: evidence, mutation: false,
                admit: admit,
                check: {
                    try check()
                    try authority.check()
                    try site.checkBinding(binding)
                }, redirect: { request in
                    try check()
                    try authority.check()
                    guard let url = request.url, site.allowsServerURL(url, binding: binding, allowQuery: true) else {
                        throw PluginActionFailure.policyDenied
                    }
                    var request = request
                    request.setValue(nil, forHTTPHeaderField: "Cookie")
                    for (name, value) in HTTPCookie.requestHeaderFields(
                        with: self.cookies.cookies(pluginID: binding.pluginID, for: url)) {
                        request.setValue(value, forHTTPHeaderField: name)
                    }
                    return request
                })
            let response = try await perform(request, body: nil, delegate: delegate, authority: authority)
            let file = try files.finish(handle: handle, invocation: invocation)
            return .downloaded(file: file, status: response.status)
        } catch {
            files.remove(handle: handle, invocation: invocation)
            throw error
        }
    }

    func upload(_ server: ServerRequest, fields: [MultipartField], file: MultipartFile,
                invocation: UUID, binding: PluginOriginBinding, site: PluginSiteAuthority,
                authority: NetworkRequestAuthority, evidence: PluginActionDispatchEvidence,
                admit: @escaping @Sendable (@Sendable () -> Void) throws -> Void,
                check: @escaping @Sendable () throws -> Void) async throws -> HostStepResult {
        let boundary = "Ito-" + UUID().uuidString
        let body = try multipart(fields: fields, file: file, boundary: boundary, invocation: invocation, check: check)
        defer { files.remove(handle: body.handle, invocation: invocation) }
        var request = try makeRequest(server, method: "POST", binding: binding, site: site, authority: authority, check: check)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.sizeBytes), forHTTPHeaderField: "Content-Length")
        let delegate = PluginActionTransferDelegate(pluginID: binding.pluginID, trust: trust,
            files: files, invocation: invocation, downloadHandle: nil, evidence: evidence, mutation: true,
            admit: admit,
            check: {
                try check()
                try authority.check()
                try site.checkBinding(binding)
            }, redirect: { _ in throw PluginActionFailure.policyDenied })
        let receipt = try await perform(request, body: try files.resolve(handle: body.handle, invocation: invocation),
                                        delegate: delegate, authority: authority)
        return .uploaded(receipt: receipt)
    }

    private func makeRequest(_ server: ServerRequest, method: String, binding: PluginOriginBinding,
                             site: PluginSiteAuthority, authority: NetworkRequestAuthority,
                             check: () throws -> Void) throws -> URLRequest {
        try check()
        try authority.check()
        let spelling = server.url.exposeSecret()
        guard spelling.utf8.count <= 8 * 1_024, let url = URL(string: spelling),
              site.allowsServerURL(url, binding: binding, allowQuery: true) else { throw PluginActionFailure.policyDenied }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let forbidden: Set<String> = ["host", "content-length", "content-type", "transfer-encoding", "connection",
            "trailer", "te", "upgrade", "expect", "proxy-authorization", "proxy-connection", "cookie", "set-cookie"]
        var count = 0
        var names = Set<String>()
        for (name, secret) in server.headers {
            let value = secret.exposeSecret()
            count += name.utf8.count + value.utf8.count
            guard count <= 16 * 1_024, PluginActionValidation.headerToken(name),
                  names.insert(name.lowercased()).inserted, !forbidden.contains(name.lowercased()),
                  !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
                throw PluginActionFailure.policyDenied
            }
            request.setValue(value, forHTTPHeaderField: name)
        }
        let scoped = cookies.cookies(pluginID: binding.pluginID, for: url)
        for (name, value) in HTTPCookie.requestHeaderFields(with: scoped) { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func multipart(fields: [MultipartField], file: MultipartFile, boundary: String,
                           invocation: UUID, check: () throws -> Void) throws -> ActionFile {
        guard fields.count <= 16, PluginActionValidation.quotedToken(file.name),
              PluginActionValidation.quotedToken(file.filename), file.mediaType.utf8.count <= 256,
              file.mediaType.split(separator: "/").count == 2,
              file.mediaType.split(separator: "/").allSatisfy({ PluginActionValidation.headerToken(String($0)) }) else {
            throw PluginActionFailure.invalidInput
        }
        var controls = ""
        for field in fields {
            guard PluginActionValidation.quotedToken(field.name) else { throw PluginActionFailure.invalidInput }
            guard field.value.exposeSecret().utf8.count <= 64 * 1_024 - controls.utf8.count else {
                throw PluginActionFailure.sizeLimit
            }
            controls += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n\(field.value.exposeSecret())\r\n"
            guard controls.utf8.count <= 64 * 1_024 else { throw PluginActionFailure.sizeLimit }
        }
        controls += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.name)\"; filename=\"\(file.filename)\"\r\nContent-Type: \(file.mediaType)\r\n\r\n"
        let source = try files.resolve(handle: file.fileHandle, invocation: invocation)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let handle = try files.create(invocation: invocation,
            limit: PluginActionFileStore.maximumFileBytes + 128 * 1_024, mediaType: nil)
        do {
            try files.append(Data(controls.utf8), handle: handle, invocation: invocation)
            var copied: UInt64 = 0
            while true {
                try check()
                guard let bytes = try input.read(upToCount: 64 * 1_024), !bytes.isEmpty else { break }
                copied += UInt64(bytes.count)
                guard copied <= PluginActionFileStore.maximumFileBytes else { throw PluginActionFailure.sizeLimit }
                try files.append(bytes, handle: handle, invocation: invocation)
            }
            try files.append(Data("\r\n--\(boundary)--\r\n".utf8), handle: handle, invocation: invocation)
            return try files.finish(handle: handle, invocation: invocation)
        } catch {
            files.remove(handle: handle, invocation: invocation)
            throw error
        }
    }

    private func perform(_ request: URLRequest, body: URL?, delegate: PluginActionTransferDelegate,
                         authority: NetworkRequestAuthority) async throws -> HttpReceipt {
        let configuration = configuration()
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 15 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let observed = trust.observeTrustChanges(pluginID: delegate.pluginID) { delegate.cancel() }
        defer { observed.observation.cancel() }
        let generation = observed.generation
        return try await authority.perform(refusesLateResult: body == nil) {
            guard self.trust.transportGeneration(for: delegate.pluginID) == generation else {
                throw PluginActionFailure.scopeChanged
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let task: URLSessionTask
                    if let body { task = session.uploadTask(with: request, fromFile: body) } else {
                        task = session.dataTask(with: request)
                    }
                    delegate.start(task, continuation: continuation)
                }
            } onCancel: { delegate.cancel() }
        }
    }
}

/// URLSession supplies callbacks on its private serial delegate queue. A lock fences start vs cancel;
/// response buffers stay bounded even for unknown content lengths and compressed transfer bodies.
nonisolated final class PluginActionTransferDelegate: PluginTrustDelegate, URLSessionDataDelegate, @unchecked Sendable {
    let pluginID: String
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false
    private var mutationDispatched = false
    private var continuation: CheckedContinuation<HttpReceipt, Error>?
    private let files: PluginActionFileStore
    private let invocation: UUID
    private let downloadHandle: String?
    private let evidence: PluginActionDispatchEvidence
    private let mutation: Bool
    private let check: @Sendable () throws -> Void
    private let admit: @Sendable (@Sendable () -> Void) throws -> Void
    private let redirect: @Sendable (URLRequest) throws -> URLRequest
    private var response: HTTPURLResponse?
    private var receipt = Data()
    private var redirects = 0
    private var failure: Error?

    init(pluginID: String, trust: PluginTrustStore, files: PluginActionFileStore,
         invocation: UUID, downloadHandle: String?, evidence: PluginActionDispatchEvidence, mutation: Bool,
         admit: @escaping @Sendable (@Sendable () -> Void) throws -> Void,
         check: @escaping @Sendable () throws -> Void,
         redirect: @escaping @Sendable (URLRequest) throws -> URLRequest) {
        self.pluginID = pluginID
        self.files = files
        self.invocation = invocation
        self.downloadHandle = downloadHandle
        self.evidence = evidence
        self.mutation = mutation
        self.check = check
        self.admit = admit
        self.redirect = redirect
        super.init(pluginID: pluginID, trustStore: trust, recordsPending: false)
    }

    func start(_ task: URLSessionTask, continuation: CheckedContinuation<HttpReceipt, Error>) {
        lock.withLock {
            guard !cancelled else { continuation.resume(throwing: CancellationError()); return }
            do {
                try check()
                try admit {
                    self.task = task
                    self.continuation = continuation
                    if self.mutation {
                        self.mutationDispatched = true
                        self.evidence.dispatched()
                    }
                    task.resume()
                }
            } catch { continuation.resume(throwing: error) }
        }
    }

    func cancel() {
        lock.withLock { cancelled = true; task?.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        do {
            guard !mutation, redirects < 3 else { throw PluginActionFailure.policyDenied }
            let validated = try redirect(request)
            redirects += 1
            completionHandler(validated)
        } catch {
            failure = error
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, (100...599).contains(response.statusCode) else {
            failure = PluginActionFailure.invalidResponse
            completionHandler(.cancel)
            return
        }
        self.response = response
        if downloadHandle == nil && response.expectedContentLength > 64 * 1_024 {
            failure = PluginActionFailure.sizeLimit
            completionHandler(.cancel)
        } else { completionHandler(.allow) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            if let downloadHandle { try files.append(data, handle: downloadHandle, invocation: invocation) } else {
                guard data.count <= 64 * 1_024 - receipt.count else { throw PluginActionFailure.sizeLimit }
                receipt.append(data)
            }
        } catch { failure = error; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<HttpReceipt, Error>
        if let failure = failure ?? trustError ?? error { result = .failure(failure) } else if
            let response, let text = String(data: receipt, encoding: .utf8) {
            result = .success(HttpReceipt(status: UInt16(response.statusCode),
                contentType: response.mimeType, bodyUtf8: SecretValue(text)))
        } else { result = .failure(PluginActionFailure.invalidResponse) }
        let awaiting = lock.withLock { () -> CheckedContinuation<HttpReceipt, Error>? in
            if mutationDispatched {
                mutationDispatched = false
                evidence.finished(definitive: failure == nil && trustError == nil && error == nil && response != nil)
            }
            defer { continuation = nil; self.task = nil }
            return continuation
        }
        awaiting?.resume(with: result)
    }
}
