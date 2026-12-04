import Foundation
import ito_runner
import Testing
@testable import Ito

/// The headers the host describes a v3 request with: what it adds, what it leaves to the plugin, and what it
/// recomputes on a redirect.
struct RequestProfileTests {
    private static let page = URL(string: "https://site.example/series/1?tab=2#comments")!

    private static func policy(
        _ kind: FetchKindV3 = .none, initiator: URL? = nil, referrer: ReferrerPolicyV3 = .browserDefault
    ) -> RequestPolicyV3 {
        RequestPolicyV3(
            fetchKind: kind, initiator: initiator?.absoluteString, referrerPolicy: referrer, redirect: .followAny,
            maxRedirects: 3, allowance: AllowanceV3(transmissions: 1, rateLimitRetries: 0, challengeRecoveries: 0))
    }

    private static func profile(
        _ kind: FetchKindV3 = .none, initiator: URL? = nil, referrer: ReferrerPolicyV3 = .browserDefault
    ) -> RequestProfile {
        RequestProfile(policy: policy(kind, initiator: initiator, referrer: referrer), initiator: initiator)!
    }

    private static func headers(
        _ profile: RequestProfile, method: String = "GET", target: String, plugin: [String: String] = [:]
    ) -> [String: String] {
        profile.applying(to: plugin, method: method, target: URL(string: target)!)
    }

    @Test func theDefaultProfileChangesNothing() {
        #expect(RequestProfile(policy: Self.policy(), initiator: nil) == nil)
    }

    @Test func aDocumentWithoutAPageIsTheReadersOwnNavigation() {
        let result = Self.headers(Self.profile(.document), target: "https://site.example/")

        #expect(result["Sec-Fetch-Dest"] == "document")
        #expect(result["Sec-Fetch-Mode"] == "navigate")
        #expect(result["Sec-Fetch-Site"] == "none")
        #expect(result["Sec-Fetch-User"] == "?1")
        #expect(result["Accept"]?.hasPrefix("text/html") == true)
        #expect(result["Referer"] == nil)
        #expect(result["Origin"] == nil)
    }

    @Test(arguments: [
        (FetchKindV3.script, "script", "no-cors"),
        (FetchKindV3.xhr, "empty", "cors"),
        (FetchKindV3.image, "image", "no-cors")
    ])
    func eachKindDescribesItsDestinationAndMode(_ kind: FetchKindV3, _ destination: String, _ mode: String) {
        let result = Self.headers(Self.profile(kind, initiator: Self.page), target: "https://site.example/asset")

        #expect(result["Sec-Fetch-Dest"] == destination)
        #expect(result["Sec-Fetch-Mode"] == mode)
        #expect(result["Sec-Fetch-Site"] == "same-origin")
        #expect(result["Sec-Fetch-User"] == nil)
        #expect(result["Accept"] != nil)
    }

    @Test func theSiteOfARequestFollowsItsRelationToTheInitiator() {
        let profile = Self.profile(.script, initiator: Self.page)

        #expect(Self.headers(profile, target: "https://site.example/a")["Sec-Fetch-Site"] == "same-origin")
        #expect(Self.headers(profile, target: "https://cdn.site.example/a")["Sec-Fetch-Site"] == "cross-site")
        #expect(Self.headers(profile, target: "https://other.example/a")["Sec-Fetch-Site"] == "cross-site")
        #expect(Self.headers(profile, target: "https://site.example:8443/a")["Sec-Fetch-Site"] == "same-site")
        #expect(Self.headers(profile, target: "http://site.example/a")["Sec-Fetch-Site"] == "cross-site")
    }

    @Test(arguments: [FetchKindV3.script, .xhr, .image])
    func anUnknownSubresourceInitiatorCannotEstablishASameOriginRelationship(_ kind: FetchKindV3) {
        let result = Self.headers(Self.profile(kind), target: "https://site.example/asset")
        #expect(result["Sec-Fetch-Site"] == "cross-site")
    }

    @Test(arguments: [
        ("https://alice.github.io/page", "https://bob.github.io/asset"),
        ("https://alice.pages.dev/page", "https://bob.pages.dev/asset"),
        ("https://alice.k12.ak.us/page", "https://bob.k12.ak.us/asset"),
        ("https://alice.example.co.uk/page", "https://bob.example.co.uk/asset")
    ])
    func distinctHostsNeverAcquireSameSiteTrustFromASharedSuffix(_ source: String, _ target: String) {
        let profile = Self.profile(.script, initiator: URL(string: source)!)
        #expect(Self.headers(profile, target: target)["Sec-Fetch-Site"] == "cross-site")
    }

    @Test func aPluginHeaderWinsUnderAnyCase() {
        let plugin = ["accept": "application/json", "SEC-FETCH-MODE": "same-origin", "Referer": "https://plugin.example/"]
        let result = Self.headers(
            Self.profile(.xhr, initiator: Self.page), target: "https://site.example/api", plugin: plugin)

        #expect(result["accept"] == "application/json")
        #expect(result["Accept"] == nil)
        #expect(result["SEC-FETCH-MODE"] == "same-origin")
        #expect(result["Sec-Fetch-Mode"] == nil)
        #expect(result["Referer"] == "https://plugin.example/")
        #expect(result["Sec-Fetch-Dest"] == "empty")
    }

    @Test func noClientHintsAreEmitted() {
        let result = Self.headers(Self.profile(.document, initiator: Self.page), target: "https://site.example/")

        #expect(!result.keys.contains { $0.lowercased().hasPrefix("sec-ch-") })
        #expect(result["User-Agent"] == nil)
    }

    // MARK: Origin

    @Test func originIsSentForEveryMethodButGetAndHead() {
        let profile = Self.profile(.xhr, initiator: Self.page)

        #expect(Self.headers(profile, method: "GET", target: "https://site.example/a")["Origin"] == nil)
        #expect(Self.headers(profile, method: "HEAD", target: "https://site.example/a")["Origin"] == nil)
        for method in ["POST", "PUT", "DELETE", "PATCH"] {
            #expect(Self.headers(profile, method: method, target: "https://site.example/a")["Origin"] == "https://site.example")
        }
    }

    @Test func originIsSentForACrossOriginXHRButNotForACrossOriginScript() {
        #expect(Self.headers(Self.profile(.xhr, initiator: Self.page), target: "https://api.other.example/a")["Origin"]
            == "https://site.example")
        #expect(Self.headers(Self.profile(.script, initiator: Self.page), target: "https://api.other.example/a")["Origin"] == nil)
        #expect(Self.headers(Self.profile(.xhr, initiator: Self.page), target: "https://site.example/a")["Origin"] == nil)
    }

    @Test func aNonDefaultPortIsPartOfTheOrigin() {
        let initiator = URL(string: "https://site.example:8443/page")!
        let result = Self.headers(Self.profile(.xhr, initiator: initiator), method: "POST", target: "https://site.example:8443/a")

        #expect(result["Origin"] == "https://site.example:8443")
    }

    // MARK: Referer

    @Test func theDefaultReferrerIsTheFullPageForTheSameOriginWithoutItsFragment() {
        let result = Self.headers(Self.profile(.document, initiator: Self.page), target: "https://site.example/next")

        #expect(result["Referer"] == "https://site.example/series/1?tab=2")
    }

    @Test func theDefaultReferrerIsTheOriginAcrossOrigins() {
        let result = Self.headers(Self.profile(.document, initiator: Self.page), target: "https://other.example/next")

        #expect(result["Referer"] == "https://site.example/")
    }

    @Test func originOnlyNeverSendsAPath() {
        let result = Self.headers(
            Self.profile(.document, initiator: Self.page, referrer: .originOnly), target: "https://site.example/next")

        #expect(result["Referer"] == "https://site.example/")
    }

    @Test func noReferrerSendsNone() {
        let result = Self.headers(
            Self.profile(.document, initiator: Self.page, referrer: .noReferrer), target: "https://site.example/next")

        #expect(result["Referer"] == nil)
    }

    @Test(arguments: [ReferrerPolicyV3.browserDefault, .originOnly])
    func noPolicySendsAReferrerFromHTTPSToHTTP(_ policy: ReferrerPolicyV3) {
        let result = Self.headers(
            Self.profile(.document, initiator: Self.page, referrer: policy), target: "http://site.example/next")

        #expect(result["Referer"] == nil)
    }

    @Test func aReferrerCarriesNeitherUserInfoNorFragment() {
        let initiator = URL(string: "https://user:secret@site.example/page?a=1#frag")!
        let result = Self.headers(Self.profile(.document, initiator: initiator), target: "https://site.example/next")

        #expect(result["Referer"] == "https://site.example/page?a=1")
    }

    // MARK: Redirects

    @Test func aRedirectRecomputesTheReferrerAndTheSite() {
        let profile = Self.profile(.document, initiator: Self.page)
        var request = URLRequest(url: URL(string: "https://site.example/start")!)
        for (name, value) in Self.headers(profile, target: "https://site.example/start") {
            request.setValue(value, forHTTPHeaderField: name)
        }
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://site.example/series/1?tab=2")

        profile.refresh(&request, target: URL(string: "https://elsewhere.test/landing")!, pluginHeaderNames: [])

        #expect(request.value(forHTTPHeaderField: "Referer") == "https://site.example/")
        #expect(request.value(forHTTPHeaderField: "Sec-Fetch-Site") == "cross-site")
    }

    @Test func aRedirectDowngradingToHTTPDropsTheReferrer() {
        let profile = Self.profile(.document, initiator: Self.page)
        var request = URLRequest(url: URL(string: "https://site.example/start")!)
        request.setValue("https://site.example/series/1?tab=2", forHTTPHeaderField: "Referer")

        profile.refresh(&request, target: URL(string: "http://site.example/plain")!, pluginHeaderNames: [])

        #expect(request.value(forHTTPHeaderField: "Referer") == nil)
    }

    @Test func aRedirectLeavesWhatThePluginSetItself() {
        let profile = Self.profile(.document, initiator: Self.page)
        var request = URLRequest(url: URL(string: "https://site.example/start")!)
        request.setValue("https://plugin.example/", forHTTPHeaderField: "Referer")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")

        profile.refresh(
            &request, target: URL(string: "https://elsewhere.test/landing")!,
            pluginHeaderNames: ["referer", "sec-fetch-site"])

        #expect(request.value(forHTTPHeaderField: "Referer") == "https://plugin.example/")
        #expect(request.value(forHTTPHeaderField: "Sec-Fetch-Site") == "same-origin")
    }
}
