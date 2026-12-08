import Combine
import Foundation
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginActionPresentationTests {
    private static let locale = Locale(identifier: "en_US")
    private static let options = [ActionChoiceOption(value: "a", label: "A"), ActionChoiceOption(value: "b", label: "B")]

    private static func action(_ inputs: [ActionInput]) -> ActionDescriptor {
        ActionDescriptor(id: "act", title: "Act", risk: .stateChanging, inputs: inputs, enabled: true)
    }

    private static func scope(deadlineIn seconds: TimeInterval = 600) -> PluginActionPresentationScope {
        PluginActionPresentationScope(
            invocationID: UUID(), deadline: ProcessInfo.processInfo.systemUptime + seconds,
            approvedBaseURL: URL(string: "https://server.example/base/")!)
    }

    // MARK: Draft

    @Test func untouchedDefaultsAreDisplayedButNeverSubmitted() throws {
        let draft = PluginActionInputDraft(action: Self.action([
            .toggle(id: "t", title: "T", defaultValue: true),
            .choice(id: "c", title: "C", options: Self.options, defaultValue: "b"),
            .number(id: "n", title: "N", min: 0, max: 10, step: 1, defaultValue: 5),
            .multiSelect(id: "m", title: "M", options: Self.options, defaultValue: ["a"]),
            .text(id: "x", title: "X", placeholder: nil)
        ]))
        #expect(draft.toggle(for: "t", default: true))
        #expect(draft.choice(for: "c", default: "b") == "b")
        #expect(draft.selection(for: "m", default: ["a"]) == ["a"])
        let submission = try #require(draft.submission(locale: Self.locale))
        #expect(submission.values.isEmpty)
        #expect(submission.fileInputIDs.isEmpty)
        #expect(draft.isDirty == false)
    }

    @Test func touchedValuesAreSubmittedIncludingAnExplicitEmptySelection() throws {
        var draft = PluginActionInputDraft(action: Self.action([
            .toggle(id: "t", title: "T", defaultValue: true),
            .choice(id: "c", title: "C", options: Self.options, defaultValue: nil),
            .number(id: "n", title: "N", min: 0, max: 10, step: 0.5, defaultValue: nil),
            .multiSelect(id: "m", title: "M", options: Self.options, defaultValue: ["a", "b"]),
            .secret(id: "s", title: "S", kind: .password, required: true)
        ]))
        draft.set(.toggle(false), for: "t")
        draft.set(.choice("a"), for: "c")
        draft.set(.number("7.5"), for: "n")
        draft.set(.multiSelect([]), for: "m")
        draft.set(.secret("pw"), for: "s")
        let values = try #require(draft.submission(locale: Self.locale)).values
        #expect(values["t"] == .toggle(value: false))
        #expect(values["c"] == .choice(value: "a"))
        #expect(values["n"] == .number(value: 7.5))
        #expect(values["m"] == .multiSelect(values: []))
        #expect(values["s"] == .secret(value: SecretValue("pw")))
    }

    @Test func multiSelectionIsSubmittedInOfferedOrder() throws {
        var draft = PluginActionInputDraft(action: Self.action([
            .multiSelect(id: "m", title: "M", options: Self.options, defaultValue: [])
        ]))
        draft.set(.multiSelect(["b", "a"]), for: "m")
        #expect(try #require(draft.submission()).values["m"] == .multiSelect(values: ["a", "b"]))
    }

    @Test func invalidDraftsNeverLeaveTheForm() {
        func draft(_ input: ActionInput, _ entry: PluginActionInputDraft.Entry, id: String) -> PluginActionInputDraft {
            var value = PluginActionInputDraft(action: Self.action([input]))
            value.set(entry, for: id)
            return value
        }
        let number = ActionInput.number(id: "n", title: "N", min: 0, max: 10, step: 1, defaultValue: nil)
        #expect(draft(number, .number("abc"), id: "n").issues(locale: Self.locale)["n"] == .notANumber)
        #expect(draft(number, .number("11"), id: "n").issues(locale: Self.locale)["n"] == .outOfRange)
        #expect(draft(number, .number("2.5"), id: "n").issues(locale: Self.locale)["n"] == .invalidPrecision)
        #expect(draft(number, .number("2.5"), id: "n").submission(locale: Self.locale) == nil)
        let choice = ActionInput.choice(id: "c", title: "C", options: Self.options, defaultValue: nil)
        #expect(draft(choice, .choice("zzz"), id: "c").issues()["c"] == .invalidOption)
        let multi = ActionInput.multiSelect(id: "m", title: "M", options: Self.options, defaultValue: [])
        #expect(draft(multi, .multiSelect(["zzz"]), id: "m").submission() == nil)
        let secret = PluginActionInputDraft(action: Self.action([.secret(id: "s", title: "S", kind: .token, required: true)]))
        #expect(secret.issues()["s"] == .required)
        #expect(secret.submission() == nil)
    }

    @Test func emptyOptionalNumberAndSecretAreOmittedNotSubmittedAsClears() throws {
        var draft = PluginActionInputDraft(action: Self.action([
            .number(id: "n", title: "N", min: nil, max: nil, step: nil, defaultValue: 3),
            .secret(id: "s", title: "S", kind: .token, required: false)
        ]))
        draft.set(.number(""), for: "n")
        draft.set(.secret(""), for: "s")
        let values = try #require(draft.submission(locale: Self.locale)).values
        #expect(values.isEmpty)
    }

    @Test func unsupportedOrAmbiguousInputsDisableTheWholeAction() {
        #expect(PluginActionInputDraft(action: Self.action([.unknown])).isSupported == false)
        #expect(PluginActionInputDraft(action: Self.action([.unknown])).submission() == nil)
        let unknownCredential = Self.action([.secret(id: "s", title: "S", kind: .unknown, required: false)])
        #expect(PluginActionInputDraft(action: unknownCredential).isSupported == false)
        let duplicate = Self.action([.text(id: "x", title: "A", placeholder: nil), .toggle(id: "x", title: "B", defaultValue: false)])
        #expect(PluginActionInputDraft(action: duplicate).isSupported == false)
    }

    @Test func fileControlsReportOnlyTheOnesTheUserChose() throws {
        let selection = FileSelection(extensions: ["apk"], mediaTypes: [], maxBytes: 1_000)
        var draft = PluginActionInputDraft(action: Self.action([
            .file(id: "one", title: "One", selection: selection), .file(id: "two", title: "Two", selection: selection)
        ]))
        #expect(try #require(draft.submission()).fileInputIDs.isEmpty)
        draft.setFile("two", included: true)
        let submission = try #require(draft.submission())
        #expect(submission.fileInputIDs == ["two"])
        #expect(submission.values.isEmpty)
    }

    // MARK: Result wording

    @Test func onlyAnAcknowledgedDoneIsPresentedAsSuccess() {
        #expect(PluginActionResultPresentation(result: ActionResult(outcome: .done, effects: [])).tone == .success)
        #expect(PluginActionResultPresentation(result: ActionResult(outcome: .noChange, effects: [])).tone == .neutral)
        let started = PluginActionResultPresentation(result: ActionResult(outcome: .started, effects: []))
        #expect(started.tone == .neutral)
        let done = PluginActionResultPresentation(result: ActionResult(outcome: .done, effects: []))
        #expect(started.explanation != done.explanation)
        let partial = PluginActionResultPresentation(result: ActionResult(outcome: .partial(succeeded: 16, failed: 2, failures: []), effects: []))
        #expect(partial.tone == .warning)
        #expect(partial.explanation.contains("16") && partial.explanation.contains("2"))
        let step = ActionOutcome.needsHostStep(token: SecretValue("t"), step: .unknown)
        #expect(PluginActionResultPresentation(result: ActionResult(outcome: step, effects: [])).tone == .warning)
        #expect(PluginActionResultPresentation(result: ActionResult(outcome: .unknown, effects: [])).tone == .warning)
    }

    @Test func pluginMessageIsCarriedAsTrimmedDataOrDropped() {
        let message = PluginActionResultPresentation(result: ActionResult(outcome: .done, message: "  Queued 3  ", effects: []))
        #expect(message.pluginMessage == "Queued 3")
        let blank = PluginActionResultPresentation(result: ActionResult(outcome: .done, message: "   ", effects: []))
        #expect(blank.pluginMessage == nil)
    }

    @Test func failuresNeverClaimSuccessAndCancellationLeavesNoBanner() {
        #expect(PluginActionResultPresentation(failure: PluginActionFailure.cancelled) == nil)
        #expect(PluginActionResultPresentation(failure: CancellationError()) == nil)
        #expect(PluginActionResultPresentation(failure: PluginActionFailure.unknownMutationOutcome)?.tone == .warning)
        #expect(PluginActionResultPresentation(failure: PluginActionFailure.scopeChanged)?.tone == .warning)
        #expect(PluginActionResultPresentation(failure: PluginActionFailure.busy)?.tone == .neutral)
        #expect(PluginActionResultPresentation(failure: PluginActionFailure.transport)?.tone == .error)
        #expect(PluginActionResultPresentation(failure: URLError(.badServerResponse))?.tone == .error)
    }

    // MARK: Presenter

    @Test func cancelResumesAPendingFormAndDismissesIt() async throws {
        let presenter = PluginActionNativePresenter()
        let scope = Self.scope()
        let task = Task { try await presenter.collectInputs(for: Self.action([]), scope: scope) }
        for await sheet in presenter.$sheet.values where sheet != nil { break }
        presenter.cancel(invocationID: scope.invocationID)
        await #expect(throws: PluginActionFailure.cancelled) { try await task.value }
        #expect(presenter.sheet == nil)
    }

    @Test func cancellingTheAwaitingTaskDismissesTheModal() async throws {
        let presenter = PluginActionNativePresenter()
        let step = Confirmation(title: "Stop?", message: "Stops downloads", confirmLabel: "Stop")
        let task = Task { try await presenter.confirm(step: step, risk: .stateChanging, scope: Self.scope()) }
        for await prompt in presenter.$confirmation.values where prompt != nil { break }
        task.cancel()
        let confirmed = try await task.value
        #expect(confirmed == false)
        #expect(presenter.confirmation == nil)
    }

    @Test func shareWaitsForTheActivityAndCancellationReturnsFalse() async throws {
        let presenter = PluginActionNativePresenter()
        let scope = Self.scope()
        let url = URL(fileURLWithPath: "/tmp/export.json")
        let finished = Task { try await presenter.shareFile(at: url, scope: scope) }
        for await sheet in presenter.$sheet.values where sheet != nil { break }
        if case .share(let prompt)? = presenter.sheet { prompt.complete(.success(true)) }
        #expect(try await finished.value)

        presenter.sheetDismissed()
        let cancelledScope = Self.scope()
        let cancelled = Task { try await presenter.shareFile(at: url, scope: cancelledScope) }
        for await sheet in presenter.$sheet.values where sheet != nil { break }
        presenter.cancel(invocationID: cancelledScope.invocationID)
        #expect(try await cancelled.value == false)
    }

    @Test func confirmationReturnsTheUsersChoice() async throws {
        let presenter = PluginActionNativePresenter()
        let step = Confirmation(title: "Clear?", message: "Clears the queue", confirmLabel: "Clear")
        let task = Task { try await presenter.confirm(step: step, risk: .destructive, scope: Self.scope()) }
        for await prompt in presenter.$confirmation.values where prompt != nil { break }
        presenter.confirmation?.complete(.success(true))
        #expect(try await task.value)
        #expect(presenter.confirmation == nil)
    }

    @Test func onlyOnePresentationRunsAtATime() async throws {
        let presenter = PluginActionNativePresenter()
        let first = Self.scope()
        let step = Confirmation(title: "A", message: "B", confirmLabel: "C")
        let pending = Task { try await presenter.confirm(step: step, risk: .safe, scope: first) }
        for await prompt in presenter.$confirmation.values where prompt != nil { break }
        await #expect(throws: PluginActionFailure.busy) {
            try await presenter.collectInputs(for: Self.action([]), scope: Self.scope())
        }
        presenter.cancel(invocationID: first.invocationID)
        #expect(try await pending.value == false)
    }

    @Test func expiredScopeIsRejectedBeforeAnythingIsShown() async {
        let presenter = PluginActionNativePresenter()
        await #expect(throws: PluginActionFailure.expired) {
            try await presenter.collectInputs(for: Self.action([]), scope: Self.scope(deadlineIn: -1))
        }
        #expect(presenter.sheet == nil)
    }

    @Test func scopeDeadlineResumesAndDismissesAPendingForm() async throws {
        let presenter = PluginActionNativePresenter()
        await #expect(throws: PluginActionFailure.expired) {
            try await presenter.collectInputs(for: Self.action([]), scope: Self.scope(deadlineIn: 0.05))
        }
        #expect(presenter.sheet == nil)
    }

    @Test func systemDismissalOfTheSheetCancelsTheRequest() async throws {
        let presenter = PluginActionNativePresenter()
        let task = Task { try await presenter.collectInputs(for: Self.action([]), scope: Self.scope()) }
        for await sheet in presenter.$sheet.values where sheet != nil { break }
        presenter.sheetClearedBySystem()
        presenter.sheetDismissed()
        await #expect(throws: PluginActionFailure.cancelled) { try await task.value }
    }

    @Test func nextStepChainsOnlyAfterTheSheetFinishesDismissing() async throws {
        let presenter = PluginActionNativePresenter()
        let first = Task { try await presenter.collectInputs(for: Self.action([]), scope: Self.scope()) }
        for await sheet in presenter.$sheet.values where sheet != nil { break }
        if case .inputs(let request)? = presenter.sheet {
            request.complete(.success(PluginActionInputSubmission(values: [:], fileInputIDs: [])))
        }
        _ = try await first.value
        let step = Confirmation(title: "Next", message: "Step", confirmLabel: "Go")
        let second = Task { try await presenter.confirm(step: step, risk: .safe, scope: Self.scope()) }
        presenter.sheetDismissed()
        for await prompt in presenter.$confirmation.values where prompt != nil { break }
        presenter.confirmation?.complete(.success(true))
        #expect(try await second.value)
    }

    @Test func unsettledOutcomesOfferAStatusCheckAndNeverClaimFinished() {
        func presentation(_ outcome: ActionOutcome) -> PluginActionResultPresentation {
            PluginActionResultPresentation(result: ActionResult(outcome: outcome, effects: []))
        }
        #expect(presentation(.started).suggestsStatusCheck)
        #expect(presentation(.unknown).suggestsStatusCheck)
        #expect(presentation(.partial(succeeded: 1, failed: 1, failures: [])).suggestsStatusCheck)
        #expect(presentation(.done).suggestsStatusCheck == false)
        #expect(presentation(.noChange).suggestsStatusCheck == false)
        #expect(PluginActionResultPresentation(failure: PluginActionFailure.unknownMutationOutcome)?.suggestsStatusCheck == true)
    }

    @Test func confirmedButUnpublishedAndAwaitingCheckAreDistinctFromBusy() throws {
        // The plugin confirmed it, so the wording is "may have been applied", not "try again".
        let shown = try #require(PluginActionResultPresentation(failure: PluginActionFailure.confirmedResultNotShown))
        #expect(shown.tone == .warning)
        #expect(shown.suggestsStatusCheck)
        // An unknown earlier outcome refuses new work until released; that is not a transient "busy".
        let awaiting = try #require(PluginActionResultPresentation(failure: PluginActionFailure.awaitingCheck))
        let busy = try #require(PluginActionResultPresentation(failure: PluginActionFailure.busy))
        #expect(awaiting.tone == .warning)
        #expect(awaiting.title != busy.title)
        #expect(awaiting.explanation != busy.explanation)
        // A barrier is released from Manage Server, an entry's lease from Waiting Changes: different wording.
        let entry = try #require(PluginActionResultPresentation(failure: PluginActionFailure.awaitingEntryCheck))
        #expect(entry.tone == .warning)
        #expect(entry.explanation != awaiting.explanation)
        #expect(entry.explanation != busy.explanation)
    }

    @Test func failedActionLoadStillShowsAnUncertainHold() async throws {
        let service = PluginActionServiceFake()
        service.offerError = PluginActionFailure.unavailable
        service.needsCheck = true
        let model = PluginActionPresentationViewModel(service: service, pluginID: "plugin", query: ActionsQuery(target: .source))
        await model.load()
        #expect(model.loadFailed)
        #expect(model.needsServerCheck)
    }

    @Test func releaseConfirmationIsNeutralAndNeverSuggestsAnotherCheck() {
        let released = PluginActionResultPresentation.releasedAfterCheck
        #expect(released.tone == .neutral)
        #expect(released.suggestsStatusCheck == false)
    }

    @Test func rowImageLocatorsBecomePluginPipelineURLsAndNothingElse() {
        func url(_ locator: String) -> String? {
            PluginManagementImageLocator.url(pluginID: "suwayomi", locator: locator)?.absoluteString
        }
        #expect(url("api/v1/manga/1/thumbnail") == "ito://suwayomi/api/v1/manga/1/thumbnail")
        #expect(url("a/b?x=1") == "ito://suwayomi/a/b?x=1")
        for rejected in ["", "/absolute", "https://evil.example/a.png", "http:x", "javascript:alert(1)",
                         "data:image/png;base64,AAAA", "a b", "a\nb", String(repeating: "a", count: 2_049)] {
            #expect(url(rejected) == nil)
        }
        #expect(PluginManagementImageLocator.url(pluginID: "", locator: "a") == nil)
        let built = PluginManagementImageLocator.url(pluginID: "suwayomi", locator: "a/b?x=1")
        #expect(built.flatMap { try? PluginImageLocator.parse($0) } == PluginImageLocator(pluginID: "suwayomi", realURLString: "a/b?x=1"))
    }

    // MARK: OAuth paste

    @Test func pastedReturnAddressMustMatchTheKnownCallbackContract() {
        let https = CallbackTarget.https(origin: "https://app.example", path: "/oauth/return")
        #expect(PluginActionOAuthForm.matches("https://app.example/oauth/return?code=1#frag", target: https))
        #expect(PluginActionOAuthForm.matches("https://evil.example/oauth/return?code=1", target: https) == false)
        let custom = CallbackTarget.customScheme(scheme: "app", host: "cb", path: "/x")
        #expect(PluginActionOAuthForm.matches("app://cb/x?code=1", target: custom))
        #expect(PluginActionOAuthForm.matches("https://app.example/x", target: custom) == false)
        #expect(PluginActionOAuthForm.matches("https://app.example/oauth/return", target: .unknown) == false)
        #expect(PluginActionOAuthForm.matches("https://app.example/oauth/return?" + String(repeating: "a", count: 17_000), target: https) == false)
    }
}
