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
}
