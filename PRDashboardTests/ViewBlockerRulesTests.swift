import XCTest
@testable import PRDashboard

/// A saved view's rules are all optional in `views.json`. The two things that must never
/// drift: a missing field resolves to the documented default, and an explicitly written
/// value survives a round trip even when it equals that default.
final class ViewBlockerRulesTests: XCTestCase {

    private func decode(_ json: String) throws -> ViewBlockerRules {
        try JSONDecoder().decode(ViewBlockerRules.self, from: Data(json.utf8))
    }

    private func encode(_ rules: ViewBlockerRules) throws -> [String: Any] {
        let data = try JSONEncoder().encode(rules)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Defaults

    func testEmptyRulesResolveToDocumentedDefaults() {
        let resolved = ViewBlockerRules().resolved()
        XCTAssertEqual(resolved.staleHours, 48)
        XCTAssertEqual(resolved.unassignedReviewHours, 24)
        XCTAssertFalse(resolved.treatDraftAsBlocked)
        XCTAssertTrue(resolved.excludeWeekendsForStaleness)
        XCTAssertTrue(resolved.ignoreBotOnlyThreads)
        XCTAssertFalse(resolved.treatOptionalCIFailureAsBlocked)
        XCTAssertFalse(resolved.allowReadyWithoutReview)
    }

    func testPartiallyConfiguredRulesOnlyOverrideWhatWasWritten() throws {
        // The shape of a hand-edited or older file: one threshold, nothing else.
        let rules = try decode(#"{"staleHours": 72}"#)
        let resolved = rules.resolved()
        XCTAssertEqual(resolved.staleHours, 72)
        XCTAssertEqual(resolved.unassignedReviewHours, 24, "absent field must fall back")
        XCTAssertTrue(resolved.excludeWeekendsForStaleness, "absent field must fall back")
        XCTAssertTrue(rules.isEmpty == false)
        XCTAssertNil(rules.unassignedReviewHours, "absence is not materialised into a value")
    }

    func testExplicitDefaultsAreDistinguishableFromAbsentFields() throws {
        // An explicit `false` for a field whose default is `true` is a real choice and
        // must not be folded back into "not configured".
        let rules = try decode(#"{"excludeWeekendsForStaleness": false, "staleHours": 48}"#)
        XCTAssertNotNil(rules.excludeWeekendsForStaleness)
        XCTAssertEqual(rules.excludeWeekendsForStaleness, false)
        XCTAssertFalse(rules.resolved().excludeWeekendsForStaleness)

        // `staleHours: 48` equals the default but was written on purpose.
        XCTAssertEqual(rules.staleHours, 48)
        let encoded = try encode(rules)
        XCTAssertEqual(encoded["staleHours"] as? Int, 48)
        XCTAssertEqual(encoded["excludeWeekendsForStaleness"] as? Bool, false)
        XCTAssertNil(encoded["allowReadyWithoutReview"], "unset fields are not written")
    }

    func testRoundTripKeepsEveryConfiguredValue() throws {
        let original = ViewBlockerRules(
            staleHours: 12,
            unassignedReviewHours: 6,
            treatDraftAsBlocked: true,
            excludeWeekendsForStaleness: false,
            ignoreBotOnlyThreads: false,
            treatOptionalCIFailureAsBlocked: true,
            allowReadyWithoutReview: true
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ViewBlockerRules.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.resolved(), original.resolved())
    }

    // MARK: - Tolerant decoding of an unknown field

    func testUnknownRuleFieldIsIgnored() throws {
        let rules = try decode(#"{"staleHours": 60, "futureThreshold": 5}"#)
        XCTAssertEqual(rules.staleHours, 60)
        XCTAssertEqual(rules.resolved().staleHours, 60)
    }

    // MARK: - Profile defaults as the fallback base

    func testAnUnsetFieldFallsBackToTheProfileDefaultNotTheProductDefault() {
        // A profile that allows ready-without-review, and a view that set nothing: the view must
        // inherit the profile's rule, or it would disagree with Team Ops on the same PR.
        var profile = BlockerRules()
        profile.allowReadyWithoutReview = true
        profile.staleHours = 96

        let resolved = ViewBlockerRules().resolved(defaults: profile)

        XCTAssertTrue(resolved.allowReadyWithoutReview, "the profile's default is the fallback base")
        XCTAssertEqual(resolved.staleHours, 96)
    }

    func testAnExplicitViewOverrideStillBeatsTheProfileDefault() {
        var profile = BlockerRules()
        profile.treatDraftAsBlocked = true
        profile.staleHours = 96

        // The view sets draft-blocking off and its own threshold; the other fields inherit.
        let rules = ViewBlockerRules(staleHours: 12, treatDraftAsBlocked: false)
        let resolved = rules.resolved(defaults: profile)

        XCTAssertFalse(resolved.treatDraftAsBlocked, "an explicit false wins over the profile")
        XCTAssertEqual(resolved.staleHours, 12, "an explicit value wins over the profile")
        XCTAssertEqual(resolved.allowReadyWithoutReview, profile.allowReadyWithoutReview,
                       "fields the view did not set still inherit")
    }

    func testAProfileWithProductDefaultsBehavesExactlyAsBefore() {
        // The compatibility promise: `defaultBlockerRules` defaults to `BlockerRules()`, so an
        // untouched profile must resolve identically to the no-argument form.
        let rules = ViewBlockerRules(staleHours: 12)
        XCTAssertEqual(rules.resolved(defaults: BlockerRules()), rules.resolved())
    }
}
