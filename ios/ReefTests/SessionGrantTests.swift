import Foundation
import Testing
@testable import Reef

/// TIDAL's official authorize page Connect may open and the `reef://provider-oauth/td` callback, checked strictly on
/// the phone. The retired gateway's pages and `reef://session-grant` links are always refused.
struct SessionGrantTests {
    static let state = "5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea"
    static let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    static let fields = [
        "response_type=code", "client_id=reefClient_01.~-", "redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd",
        "scope=user.read+playback", "code_challenge_method=S256", "code_challenge=\(challenge)", "state=\(state)",
    ]
    static let query = fields.joined(separator: "&")
    static let page = "https://login.tidal.com/authorize?" + query

    static func page(replacing name: String, with field: String?) -> String {
        let kept = fields.compactMap { $0.hasPrefix(name + "=") ? field : $0 }
        return "https://login.tidal.com/authorize?" + kept.joined(separator: "&")
    }

    static func page(adding field: String) -> String {
        page + "&" + field
    }

    // MARK: - Authorize page

    @Test func theOfficialPageIsAccepted() {
        #expect(SessionGrant.verifiedAuthorizePage(Self.page, state: Self.state, for: .td) == URL(string: Self.page))
        let spaced = Self.page(replacing: "scope", with: "scope=user.read%20playback")
        #expect(SessionGrant.verifiedAuthorizePage(spaced, state: Self.state, for: .td) != nil)
        let reordered = "https://login.tidal.com/authorize?" + Self.fields.reversed().joined(separator: "&")
        #expect(SessionGrant.verifiedAuthorizePage(reordered, state: Self.state, for: .td) != nil)
        // The server's fixture page is the same shape.
        let fixtureState = FixtureServer.oauthState(1)
        #expect(SessionGrant.isState(fixtureState))
        #expect(SessionGrant.verifiedAuthorizePage(FixtureServer.authorizePage(state: fixtureState),
                                                   state: fixtureState, for: .td) != nil)
    }

    @Test(arguments: ProviderKey.allCases.filter { $0 != .td })
    func onlyTIDALSignsInThisWay(_ key: ProviderKey) {
        #expect(SessionGrant.verifiedAuthorizePage(Self.page, state: Self.state, for: key) == nil)
    }

    static let refusedPages: [String] = [
        // Origin and shape.
        "http://login.tidal.com/authorize?" + query,
        "https://login.tidal.com:443/authorize?" + query,
        "https://user@login.tidal.com/authorize?" + query,
        "https://user:pw@login.tidal.com/authorize?" + query,
        "https://login.tidal.com.evil.test/authorize?" + query,
        "https://evil.test/authorize?" + query,
        "https://LOGIN.tidal.com/authorize?" + query,
        "https://login.tidal.com/authorize/?" + query,
        "https://login.tidal.com/oauth2/authorize?" + query,
        "https://login.tidal.com/Authorize?" + query,
        "https://login.tidal.com/authorize",
        "https://login.tidal.com/authorize?",
        page + "#fragment",
        page.replacing("/authorize", with: "\\authorize"),
        page + "&",
        " " + page,
        // The retired gateway's page, also with an official-looking callback.
        "https://api.zarz.moe/v2/challenge?cb=reef%3A%2F%2Fsession-grant%3Fcb_version%3Dv2grant%26state%3D\(state)",
        "https://api.zarz.moe/authorize?" + query,
        // Fields.
        page(adding: "state=\(state)"),
        page(adding: "client_id=other_client"),
        page(adding: "prompt=login"),
        page(adding: "%73tate=\(state)"),
        page(replacing: "state", with: "%73tate=\(state)"),
        page(replacing: "response_type", with: "response_type=token"),
        page(replacing: "response_type", with: nil),
        page(replacing: "client_id", with: "client_id=short"),
        page(replacing: "client_id", with: "client_id=" + String(repeating: "c", count: 129)),
        page(replacing: "client_id", with: "client_id=bad%2Fid12"),
        page(replacing: "client_id", with: nil),
        page(replacing: "redirect_uri", with: "redirect_uri=reef%3A%2F%2Fsession-grant"),
        page(replacing: "redirect_uri", with: "redirect_uri=reef%3A%2F%2Fprovider-oauth%2Fqb"),
        page(replacing: "redirect_uri", with: "redirect_uri=https%3A%2F%2Fevil.test%2Fcb"),
        page(replacing: "redirect_uri", with: "redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd%2F"),
        page(replacing: "scope", with: "scope=user.read"),
        page(replacing: "scope", with: "scope=user.read+playback+offline"),
        page(replacing: "scope", with: "scope=playback+user.read"),
        page(replacing: "code_challenge_method", with: "code_challenge_method=plain"),
        page(replacing: "code_challenge", with: "code_challenge=short"),
        page(replacing: "code_challenge", with: "code_challenge=\(challenge)A"),
        page(replacing: "code_challenge", with: nil),
        page(replacing: "state", with: "state=" + String(state.dropLast()) + "x"),
        page(replacing: "state", with: nil),
        page(replacing: "state", with: "state=\(state)%"),
        page(replacing: "state", with: "state=%ZZ"),
        page(replacing: "client_id", with: "client_id=client%00id12"),
        "https://login.tidal.com/authorize?" + query + "&" + String(repeating: "a", count: 4100),
    ]

    @Test(arguments: refusedPages)
    func everyOtherPageIsRefused(_ text: String) {
        #expect(SessionGrant.verifiedAuthorizePage(text, state: Self.state, for: .td) == nil)
    }

    @Test func aPageForAnotherOrMalformedStateIsRefused() {
        #expect(SessionGrant.verifiedAuthorizePage(Self.page, state: String(Self.state.dropLast()) + "Q", for: .td) == nil)
        #expect(SessionGrant.verifiedAuthorizePage(Self.page, state: "short", for: .td) == nil)
    }

    // MARK: - Callback

    @Test func aCanonicalCallbackParsesInAnyFieldOrder() throws {
        let callback = try SessionGrant.parse("reef://provider-oauth/td?state=\(Self.state)&code=c.1~x-Y_z/+:")
        #expect(callback.state == Self.state && callback.outcome == .code("c.1~x-Y_z/+:"))
        let reordered = try SessionGrant.parse("reef://provider-oauth/td?code=a%2Bb&state=\(Self.state)")
        #expect(reordered.outcome == .code("a+b"))
        let longest = String(repeating: "c", count: 2048)
        #expect(try SessionGrant.parse("reef://provider-oauth/td?state=\(Self.state)&code=\(longest)").outcome
            == .code(longest))
    }

    @Test func anErrorCallbackIsReadAsAFixedDenial() throws {
        let denied = try SessionGrant.parse("reef://provider-oauth/td?error=access_denied&state=\(Self.state)")
        #expect(denied.state == Self.state && denied.outcome == .denied(.accessDenied))
        let other = try SessionGrant.parse(
            "reef://provider-oauth/td?state=\(Self.state)&error=server_error&error_description=Go%20to%20evil.test")
        #expect(other.outcome == .denied(.failed))
        // The provider's text is never what the app shows.
        #expect(!SessionGrant.Denial.failed.message(for: .td).contains("evil"))
    }

    @Test(arguments: [
        ("reef://provider-oauth/td?state=\(state)", SessionGrant.Refusal.missingField),
        ("reef://provider-oauth/td?code=c", .missingField),
        ("reef://provider-oauth/td?error=access_denied", .missingField),
        ("reef://provider-oauth/td?state=\(state)&error_description=x", .missingField),
        ("reef://provider-oauth/td?state=short&code=c", .malformedState),
        ("reef://provider-oauth/td?state=\(state)A&code=c", .malformedState),
        ("reef://provider-oauth/td?state=\(state.dropLast())%21&code=c", .malformedState),
        ("reef://provider-oauth/td?state=\(state)&code=", .malformedCode),
        ("reef://provider-oauth/td?state=\(state)&code=a%20b", .malformedCode),
        ("reef://provider-oauth/td?state=\(state)&code=%0A", .malformedCode),
        ("reef://provider-oauth/td?state=\(state)&code=%09c", .malformedCode),
        ("reef://provider-oauth/td?state=\(state)&code=%C3%A9", .malformedCode),
        ("reef://provider-oauth/td?state=\(state)&code=\(String(repeating: "c", count: 2049))", .malformedCode),
        ("reef://provider-oauth/td?state=\(state)&error=Access-Denied", .malformedError),
        ("reef://provider-oauth/td?state=\(state)&error=access_denied&error_description=%0A", .malformedError),
        ("reef://provider-oauth/td?state=\(state)&error=x&error_description=\(String(repeating: "d", count: 1025))",
         .malformedError),
        ("reef://provider-oauth/td?state=\(state)&code=c&code=d", .duplicateField),
        ("reef://provider-oauth/td?state=\(state)&state=\(state)&code=c", .duplicateField),
        ("reef://provider-oauth/td?state=\(state)&code=c&iss=x", .unknownField),
        ("reef://provider-oauth/td?state=\(state)&code=c&error=access_denied", .unknownField),
        ("reef://provider-oauth/td?state=\(state)&code=c&error_description=x", .unknownField),
        ("reef://provider-oauth/td?%73tate=\(state)&code=c", .unknownField),
        ("reef://provider-oauth/td?state=\(state)&%63ode=c", .unknownField),
        ("reef://provider-oauth/td?state=\(state)&grant=g", .unknownField),
        // A callback nested inside another one.
        ("reef://provider-oauth/td?state=\(state)&code=c&cb=reef://provider-oauth/td?state=\(state)", .unknownField),
        ("reef://session-grant?cb=reef://provider-oauth/td?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code=c%", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code=%ZZ", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code=c&", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code=c#f", .notACallback),
        ("reef://provider-oauth/td/?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/td/x?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/qb?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/TD?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth:1/td?state=\(state)&code=c", .notACallback),
        ("reef://u@provider-oauth/td?state=\(state)&code=c", .notACallback),
        ("REEF://provider-oauth/td?state=\(state)&code=c", .notACallback),
        ("https://provider-oauth/td?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/td", .notACallback),
        (" reef://provider-oauth/td?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code=é", .notACallback),
        ("reef://provider-oauth/td?state=\(state)&code=c\u{7}", .notACallback),
        // The retired gateway's callbacks, always.
        ("reef://session-grant?cb_version=v2grant&state=\(state)&grant=g", .notACallback),
        ("https://api.zarz.moe/v2/callback?state=\(state)&code=c", .notACallback),
        ("reef://provider-oauth/td?" + String(repeating: "a", count: 9000), .tooLong),
    ])
    func malformedCallbacksAreRefused(_ text: String, _ refusal: SessionGrant.Refusal) {
        #expect(throws: refusal) { try SessionGrant.parse(text) }
    }

    @Test func theCodeNeverShowsInDescriptionsOrMirrors() throws {
        let callback = try SessionGrant.parse("reef://provider-oauth/td?state=\(Self.state)&code=TOPSECRET1")
        #expect(!String(describing: callback).contains("TOPSECRET1"))
        #expect(!String(reflecting: callback).contains("TOPSECRET1"))
        #expect(!"\(callback)".contains("TOPSECRET1"))
        #expect(!"\(callback.outcome)".contains("TOPSECRET1"))
        #expect(!String(reflecting: callback.outcome).contains("TOPSECRET1"))
        var dumped = ""
        dump(callback, to: &dumped)
        dump(callback.outcome, to: &dumped)
        #expect(!dumped.contains("TOPSECRET1"))
    }
}
