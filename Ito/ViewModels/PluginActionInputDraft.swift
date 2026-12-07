import Foundation
import ito_runner

/// Draft of the typed inputs an action offers. Presentation defaults are never evidence of an edit:
/// only controls the user touched are submitted, so an untouched field is omitted. Secret controls have
/// no default or prefill. The backend re-validates everything; this only keeps invalid drafts from leaving the form.
nonisolated struct PluginActionInputDraft: Sendable {
    enum Entry: Sendable {
        case text(String)
        case number(String)
        case toggle(Bool)
        case choice(String)
        case multiSelect(Set<String>)
        case secret(String)
    }

    enum Issue: Equatable, Sendable {
        case required
        case notANumber
        case outOfRange
        case invalidPrecision
        case invalidOption
    }

    let inputs: [ActionInput]
    private(set) var entries: [String: Entry] = [:]
    private(set) var files: Set<String> = []

    init(action: ActionDescriptor) { inputs = action.inputs }

    static func identifier(of input: ActionInput) -> String? {
        switch input {
        case .text(let id, _, _), .toggle(let id, _, _), .choice(let id, _, _, _),
             .number(let id, _, _, _, _, _), .secret(let id, _, _, _),
             .multiSelect(let id, _, _, _), .file(let id, _, _): return id
        case .unknown: return nil
        }
    }

    /// An unknown input, unknown credential kind or duplicate id disables the whole action rather
    /// than running it with an incomplete request.
    var isSupported: Bool {
        var seen = Set<String>()
        for input in inputs {
            guard let id = Self.identifier(of: input), seen.insert(id).inserted else { return false }
            if case .secret(_, _, .unknown, _) = input { return false }
        }
        return true
    }

    var isDirty: Bool { !entries.isEmpty || !files.isEmpty }

    mutating func set(_ entry: Entry, for id: String) { entries[id] = entry }
    mutating func untouch(_ id: String) { entries[id] = nil }
    mutating func setFile(_ id: String, included: Bool) {
        if included { files.insert(id) } else { files.remove(id) }
    }

    func includesFile(_ id: String) -> Bool { files.contains(id) }

    // MARK: Display (defaults appear, but are not edits)

    func text(for id: String) -> String {
        switch entries[id] {
        case .text(let value)?, .number(let value)?, .secret(let value)?: return value
        default: return ""
        }
    }

    func toggle(for id: String, default value: Bool) -> Bool {
        if case .toggle(let touched)? = entries[id] { return touched }
        return value
    }

    func choice(for id: String, default value: String?) -> String? {
        if case .choice(let touched)? = entries[id] { return touched }
        return value
    }

    func selection(for id: String, default values: [String]) -> Set<String> {
        if case .multiSelect(let touched)? = entries[id] { return touched }
        return Set(values)
    }

    // MARK: Validation and submission

    func issues(locale: Locale = .current) -> [String: Issue] {
        var found: [String: Issue] = [:]
        for input in inputs {
            switch input {
            case .secret(let id, _, _, let required):
                if required, text(for: id).isEmpty { found[id] = .required }
            case .number(let id, _, let minimum, let maximum, let step, _):
                guard case .number(let raw)? = entries[id], !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                guard let number = Self.parse(raw, locale: locale) else { found[id] = .notANumber; continue }
                if minimum.map({ number < $0 }) ?? false || maximum.map({ number > $0 }) ?? false {
                    found[id] = .outOfRange
                } else if let step, !Self.isOnStep(number, minimum: minimum, step: step) {
                    found[id] = .invalidPrecision
                }
            case .choice(let id, _, let options, _):
                if case .choice(let value)? = entries[id], !options.contains(where: { $0.value == value }) { found[id] = .invalidOption }
            case .multiSelect(let id, _, let options, _):
                if case .multiSelect(let values)? = entries[id], !values.isSubset(of: Set(options.map(\.value))) { found[id] = .invalidOption }
            default:
                break
            }
        }
        return found
    }

    /// Touched, valid values only; nil when unsupported or any issue remains.
    func submission(locale: Locale = .current) -> PluginActionInputSubmission? {
        guard isSupported, issues(locale: locale).isEmpty else { return nil }
        var values: [String: InputValue] = [:]
        var fileIDs = Set<String>()
        for input in inputs {
            switch input {
            case .text(let id, _, _):
                if case .text(let value)? = entries[id] { values[id] = .text(value: value) }
            case .toggle(let id, _, _):
                if case .toggle(let value)? = entries[id] { values[id] = .toggle(value: value) }
            case .choice(let id, _, _, _):
                if case .choice(let value)? = entries[id] { values[id] = .choice(value: value) }
            case .number(let id, _, _, _, _, _):
                if case .number(let raw)? = entries[id], let number = Self.parse(raw, locale: locale) {
                    values[id] = .number(value: number)
                }
            case .secret(let id, _, _, _):
                if case .secret(let value)? = entries[id], !value.isEmpty { values[id] = .secret(value: SecretValue(value)) }
            case .multiSelect(let id, _, let options, _):
                if case .multiSelect(let selected)? = entries[id] {
                    values[id] = .multiSelect(values: options.map(\.value).filter(selected.contains))
                }
            case .file(let id, _, _):
                if files.contains(id) { fileIDs.insert(id) }
            case .unknown:
                return nil
            }
        }
        return PluginActionInputSubmission(values: values, fileInputIDs: fileIDs)
    }

    static func parse(_ text: String, locale: Locale = .current) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        guard let value = formatter.number(from: trimmed)?.doubleValue, value.isFinite else { return nil }
        return value
    }

    private static func isOnStep(_ number: Double, minimum: Double?, step: Double) -> Bool {
        guard step.isFinite, step > 0 else { return false }
        let count = (number - (minimum ?? 0)) / step
        return abs(count - count.rounded()) <= max(1, abs(count)) * 1e-10
    }
}
