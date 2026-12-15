import XCTest
@testable import PRDashboard

final class PRMutePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

    private func store() -> (UserDefaultsPRMuteStore, UserDefaults) {
        let suite = "pr-mute-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (UserDefaultsPRMuteStore(defaults: defaults), defaults)
    }

    // MARK: - The four states

    func testNoRecordMeansNotMuted() {
        XCTAssertFalse(PRMutePolicy.isMuted(.none, at: t0, prMerged: false))
    }

    func testATimedMuteEndsWhenItReachesItsDate() {
        let state = PRMuteState.until(at(3600))
        XCTAssertTrue(PRMutePolicy.isMuted(state, at: t0, prMerged: false))
        XCTAssertFalse(PRMutePolicy.isMuted(state, at: at(3600), prMerged: false))
    }

    func testUntilMergedEndsOnlyOnAMerge() {
        XCTAssertTrue(PRMutePolicy.isMuted(.untilMerged, at: at(999_999), prMerged: false))
        XCTAssertFalse(PRMutePolicy.isMuted(.untilMerged, at: at(1), prMerged: true))
    }

    func testTheLegacyRecordNeverExpiresAndSurvivesAMerge() {
        XCTAssertTrue(PRMutePolicy.isMuted(.legacyIndefinite, at: at(10_000_000), prMerged: false))
        XCTAssertTrue(PRMutePolicy.isMuted(.legacyIndefinite, at: at(10_000_000), prMerged: true),
                      "the old record promised no horizon; a merge does not release it")
    }

    func testALegacyRecordOutranksANewOne() {
        XCTAssertEqual(PRMutePolicy.effective(new: .until(at(60)), legacy: true), .legacyIndefinite)
        XCTAssertEqual(PRMutePolicy.effective(new: .untilMerged, legacy: false), .untilMerged)
        XCTAssertEqual(PRMutePolicy.effective(new: nil, legacy: false), .none)
    }

    func testATimedRecordWithoutADateIsReadAsUntilMergedNotAsNever() {
        let broken = PRMuteRecord(horizon: .until, until: nil)
        XCTAssertEqual(broken.state(), .untilMerged,
                       "a record that would otherwise never expire must not be treated as expired")
    }

    // MARK: - Reading and ending a mute

    func testALegacyEntryShowsAndOnlyUnmuteEndsIt() {
        let (backing, defaults) = store()
        defaults.set(["kong/kong#42"], forKey: UserDefaultsPRMuteStore.legacyKey)
        let resolver = PRMuteResolver(store: backing, login: "viewer")

        XCTAssertEqual(resolver.state(for: "kong/kong#42"), .legacyIndefinite)
        XCTAssertTrue(PRMutePolicy.isMuted(resolver.state(for: "kong/kong#42"),
                                           at: at(10_000_000), prMerged: true))
        resolver.unmute("kong/kong#42")
        XCTAssertEqual(resolver.state(for: "kong/kong#42"), .none)
    }

    func testUnmuteClearsOnlyThisPullRequestOnThisAccount() {
        let (backing, defaults) = store()
        defaults.set(["kong/kong#42"], forKey: UserDefaultsPRMuteStore.legacyKey)
        backing.set(PRMuteRecord.hours(2, from: t0), login: "viewer", identity: "kong/kong#42")
        backing.set(PRMuteRecord.hours(2, from: t0), login: "viewer", identity: "kong/kong#7")
        backing.set(PRMuteRecord.hours(2, from: t0), login: "other", identity: "kong/kong#42")

        PRMuteResolver(store: backing, login: "viewer").unmute("kong/kong#42")

        XCTAssertEqual(PRMuteResolver(store: backing, login: "viewer").state(for: "kong/kong#42"), .none)
        XCTAssertEqual(PRMuteResolver(store: backing, login: "viewer").state(for: "kong/kong#7"),
                       .until(at(7200)))
        XCTAssertEqual(PRMuteResolver(store: backing, login: "other").state(for: "kong/kong#42"),
                       .until(at(7200)),
                       "another account's record is a different conversation")
        XCTAssertFalse(backing.legacyIdentities().contains("kong/kong#42"))
    }

    func testRecordsSurviveANewStoreOverTheSameDefaults() {
        let (backing, defaults) = store()
        backing.set(PRMuteRecord.hours(24, from: t0), login: "viewer", identity: "kong/kong#9")
        let reloaded = PRMuteResolver(store: UserDefaultsPRMuteStore(defaults: defaults), login: "viewer")
        XCTAssertEqual(reloaded.state(for: "kong/kong#9"), .until(at(86_400)))
    }

    func testALegacyRecordKeepsWinningAfterANewRecordExpires() {
        let (backing, defaults) = store()
        defaults.set(["kong/kong#5"], forKey: UserDefaultsPRMuteStore.legacyKey)
        backing.set(PRMuteRecord.hours(1, from: t0), login: "viewer", identity: "kong/kong#5")
        let resolver = PRMuteResolver(store: backing, login: "viewer")
        XCTAssertEqual(resolver.state(for: "kong/kong#5"), .legacyIndefinite)
        XCTAssertTrue(PRMutePolicy.isMuted(resolver.state(for: "kong/kong#5"),
                                           at: at(86_400), prMerged: false))
    }
}
