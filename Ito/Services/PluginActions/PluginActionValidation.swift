import Foundation
import ito_runner

nonisolated enum PluginActionFailure: Error, Equatable, Sendable {
    case unavailable, invalidInput, policyDenied, scopeChanged, expired, cancelled
    case sizeLimit, diskCapacity, invalidResponse, invalidCallback, replay, busy, transport, unknownMutationOutcome
    /// The plugin confirmed the mutation, then the server or account changed before Ito could publish the result.
    case confirmedResultNotShown
    /// Refused because an earlier request's outcome is unknown and only the person can release it; not "another action is running".
    case awaitingCheck
    /// Same, but only an entry's own uncertain lease blocks it, which is released from Sync Settings, not Manage Server.
    case awaitingEntryCheck
}

nonisolated enum PluginActionValidation {
    static func inputs(_ values: [String: InputValue], offered: [ActionInput],
                       validateFile: (ActionFile, FileSelection) throws -> Void) throws {
        var ids = Set<String>()
        for input in offered {
            let id: String
            switch input {
            case .text(let value, _, _), .toggle(let value, _, _), .choice(let value, _, _, _),
                 .number(let value, _, _, _, _, _), .secret(let value, _, _, _),
                 .multiSelect(let value, _, _, _), .file(let value, _, _): id = value
            case .unknown: throw PluginActionFailure.invalidInput
            }
            guard ids.insert(id).inserted else { throw PluginActionFailure.invalidInput }
            guard let value = values[id] else {
                if case .secret(_, _, _, true) = input { throw PluginActionFailure.invalidInput }
                continue
            }
            switch (input, value) {
            case (.text, .text), (.toggle, .toggle): break
            case (.secret(_, _, let kind, _), .secret(let secret)):
                guard kind != .unknown, secret.exposeSecret().utf8.count <= 16 * 1_024 else {
                    throw PluginActionFailure.invalidInput
                }
            case (.choice(_, _, let options, _), .choice(let selected)):
                guard options.contains(where: { $0.value == selected }) else { throw PluginActionFailure.invalidInput }
            case (.multiSelect(_, _, let options, _), .multiSelect(let selected)):
                guard Set(selected).count == selected.count,
                      Set(selected).isSubset(of: Set(options.map(\.value))) else { throw PluginActionFailure.invalidInput }
            case (.number(_, _, let minimum, let maximum, let step, _), .number(let number)):
                guard number.isFinite, minimum.map({ number >= $0 }) ?? true,
                      maximum.map({ number <= $0 }) ?? true else { throw PluginActionFailure.invalidInput }
                if let step {
                    guard step.isFinite, step > 0 else { throw PluginActionFailure.invalidInput }
                    let count = (number - (minimum ?? 0)) / step
                    guard abs(count - count.rounded()) <= max(1, abs(count)) * 1e-10 else {
                        throw PluginActionFailure.invalidInput
                    }
                }
            case (.file(_, _, let selection), .file(let file)): try validateFile(file, selection)
            default: throw PluginActionFailure.invalidInput
            }
        }
        guard Set(values.keys).isSubset(of: ids) else { throw PluginActionFailure.invalidInput }
    }

    static func callback(_ value: SecretValue, request: OAuthRequest) throws -> SecretValue {
        let original = value.exposeSecret()
        guard original.utf8.count <= 16 * 1_024,
              !original.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
              let callback = URLComponents(string: original), callback.user == nil, callback.password == nil else {
            throw PluginActionFailure.invalidCallback
        }
        switch request.callback {
        case .https(let origin, let path):
            guard let expected = URLComponents(string: origin), expected.scheme == "https",
                  expected.host != nil, expected.user == nil, expected.password == nil,
                  expected.query == nil, expected.fragment == nil,
                  expected.percentEncodedPath.isEmpty || expected.percentEncodedPath == "/",
                  callback.scheme == expected.scheme,
                  callback.host?.lowercased() == expected.host?.lowercased(),
                  (callback.port ?? 443) == (expected.port ?? 443),
                  callback.percentEncodedPath == path else { throw PluginActionFailure.invalidCallback }
        case .customScheme(let scheme, let host, let path):
            guard scheme != "http", scheme != "https", callback.scheme == scheme, callback.host == host, callback.port == nil,
                  callback.percentEncodedPath == path else { throw PluginActionFailure.invalidCallback }
        case .unknown: throw PluginActionFailure.invalidCallback
        }
        if let expected = request.expectedState {
            var items = callback.queryItems ?? []
            if let fragment = callback.percentEncodedFragment {
                var fragmentComponents = URLComponents()
                fragmentComponents.percentEncodedQuery = fragment
                items += fragmentComponents.queryItems ?? []
            }
            let states = items.filter { $0.name == "state" }
            guard states.count == 1, states[0].value == expected.exposeSecret() else {
                throw PluginActionFailure.invalidCallback
            }
        }
        return value
    }

    static func headerToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                || "!#$%&'*+-.^_`|~".utf8.contains($0)
        }
    }

    static func quotedToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy {
            $0 >= 32 && $0 < 127 && $0 != 34 && $0 != 92 && $0 != 47
        } && value != "." && value != ".."
    }
}
