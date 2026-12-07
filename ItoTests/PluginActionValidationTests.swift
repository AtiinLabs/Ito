import Foundation
import Testing
import ito_runner
@testable import Ito

struct PluginActionValidationTests {
    @Test func rejectsUnadvertisedAndDuplicateChoices() throws {
        let options = [ActionChoiceOption(value: "native-score", label: "Score")]
        let input = ActionInput.multiSelect(id: "scores", title: "Scores", options: options, defaultValue: [])
        #expect(throws: PluginActionFailure.invalidInput) {
            try PluginActionValidation.inputs(["scores": .multiSelect(values: ["native-score", "native-score"])],
                                               offered: [input], validateFile: { _, _ in })
        }
        #expect(throws: PluginActionFailure.invalidInput) {
            try PluginActionValidation.inputs(["scores": .multiSelect(values: ["rounded-score"])],
                                               offered: [input], validateFile: { _, _ in })
        }
        try PluginActionValidation.inputs(["scores": .multiSelect(values: [])], offered: [input], validateFile: { _, _ in })
        try PluginActionValidation.inputs([:], offered: [input], validateFile: { _, _ in })
    }

    @Test func rejectsUnknownInputsAndUntouchedDefaultsAreNotSubmitted() throws {
        #expect(throws: PluginActionFailure.invalidInput) {
            try PluginActionValidation.inputs([:], offered: [.unknown], validateFile: { _, _ in })
        }
        #expect(throws: PluginActionFailure.invalidInput) {
            try PluginActionValidation.inputs(["extra": .toggle(value: true)],
                offered: [.toggle(id: "known", title: "Known", defaultValue: false)], validateFile: { _, _ in })
        }
    }

    @Test func callbackPreservesFullURLAndRejectsWrongStatePortPathOrDuplicateState() throws {
        let request = OAuthRequest(authorizationUrl: SecretValue("https://provider.example/auth"),
            callback: .https(origin: "https://callback.example:8443", path: "/return"), expectedState: SecretValue("s"))
        let exact = SecretValue("https://callback.example:8443/return?state=s&code=secret#token=opaque")
        #expect(try PluginActionValidation.callback(exact, request: request).exposeSecret() == exact.exposeSecret())
        for candidate in ["https://callback.example/return?state=s", "https://callback.example:8443/return/?state=s",
            "https://callback.example:8443/return?state=wrong", "https://callback.example:8443/return?state=s&state=s",
            "https://callback.example:8443/return?state=s#state=s", "https://callback.example:8443/%72eturn?state=s"] {
            #expect(throws: PluginActionFailure.invalidCallback) {
                try PluginActionValidation.callback(SecretValue(candidate), request: request)
            }
        }
    }

    @Test func customCallbackRejectsUnregisteredAuthority() throws {
        let request = OAuthRequest(authorizationUrl: SecretValue("https://provider.example/auth"),
            callback: .customScheme(scheme: "ito-auth", host: "callback", path: "/done"))
        #expect(throws: PluginActionFailure.invalidCallback) {
            try PluginActionValidation.callback(SecretValue("ito-auth://other/done?code=secret"), request: request)
        }
        #expect(throws: PluginActionFailure.invalidCallback) {
            try PluginActionValidation.callback(SecretValue("ito-auth://callback:123/done?code=secret"), request: request)
        }
    }

}
