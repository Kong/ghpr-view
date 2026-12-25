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

    private func account(login: String = "viewer",
                         nodeID: String = "U_VIEWER",
                         endpoint: String = "https://api.github.com/graphql") -> MonitorAccountKey {
        MonitorAccountKey(endpoint: endpoint, viewerNodeID: nodeID, login: login)
    }

    private let viewer = MonitorAccountKey(endpoint: "https://api.github.com/graphql", viewerNodeID: "U_VIEWER", login: "viewer")
    private let other = MonitorAccountKey(endpoint: "https://api.github.com/graphql", viewerNodeID: "U_OTHER", login: "other")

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
        defaults.set(["sampleorg/sampleorg#42"], forKey: UserDefaultsPRMuteStore.legacyKey)
        let resolver = PRMuteResolver(store: backing, account: viewer)

        XCTAssertEqual(resolver.state(for: "sampleorg/sampleorg#42"), .legacyIndefinite)
        XCTAssertTrue(PRMutePolicy.isMuted(resolver.state(for: "sampleorg/sampleorg#42"),
                                           at: at(10_000_000), prMerged: true))
        resolver.unmute("sampleorg/sampleorg#42")
        XCTAssertEqual(resolver.state(for: "sampleorg/sampleorg#42"), .none)
    }

    func testUnmuteClearsOnlyThisPullRequestOnThisAccount() {
        let (backing, defaults) = store()
        defaults.set(["sampleorg/sampleorg#42"], forKey: UserDefaultsPRMuteStore.legacyKey)
        backing.set(PRMuteRecord.hours(2, from: t0), account: viewer, identity: "sampleorg/sampleorg#42")
        backing.set(PRMuteRecord.hours(2, from: t0), account: viewer, identity: "sampleorg/sampleorg#7")
        backing.set(PRMuteRecord.hours(2, from: t0), account: other, identity: "sampleorg/sampleorg#42")

        PRMuteResolver(store: backing, account: viewer).unmute("sampleorg/sampleorg#42")

        XCTAssertEqual(PRMuteResolver(store: backing, account: viewer).state(for: "sampleorg/sampleorg#42"), .none)
        XCTAssertEqual(PRMuteResolver(store: backing, account: viewer).state(for: "sampleorg/sampleorg#7"),
                       .until(at(7200)))
        XCTAssertEqual(PRMuteResolver(store: backing, account: other).state(for: "sampleorg/sampleorg#42"),
                       .until(at(7200)),
                       "another account's record is a different conversation")
        XCTAssertFalse(backing.legacyIdentities().contains("sampleorg/sampleorg#42"))
    }

    func testRecordsSurviveANewStoreOverTheSameDefaults() {
        let (backing, defaults) = store()
        backing.set(PRMuteRecord.hours(24, from: t0), account: viewer, identity: "sampleorg/sampleorg#9")
        let reloaded = PRMuteResolver(store: UserDefaultsPRMuteStore(defaults: defaults), account: viewer)
        XCTAssertEqual(reloaded.state(for: "sampleorg/sampleorg#9"), .until(at(86_400)))
    }

    // MARK: - The card's identity is the one the write used

    /// A mute record is written under the pull request's own reference, so the card must ask under
    /// that same spelling. The activity ledger's identity is lower-cased, and asking with it misses
    /// the record on every repository with a capital in its name: the card offered "Mute" while
    /// delivery obeyed a mute the person had already set.
    func testAMixedCaseRepositoryCardFindsTheMuteThatDeliveryObeys() {
        let (backing, defaults) = store()
        let reference = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42)
        backing.set(PRMuteRecord.hours(2, from: t0), account: viewer, identity: reference.identifier)
        defaults.set([reference.identifier], forKey: UserDefaultsPRMuteStore.legacyKey)
        let resolver = PRMuteResolver(store: backing, account: viewer)
        let ledger = reference.identifier.lowercased()
        XCTAssertEqual(ledger, "sampleorg/sampleorg#42")

        XCTAssertEqual(resolver.state(for: ledger), .none,
                       "the ledger's spelling is not the key the record was written under")

        let lookup = ActivityMuteLookup.identity(ledger: ledger, matched: reference)
        XCTAssertEqual(lookup, "SampleOrg/sampleorg#42")
        XCTAssertEqual(resolver.state(for: lookup), .legacyIndefinite)
        XCTAssertTrue(PRMutePolicy.isMuted(resolver.state(for: lookup), at: at(1), prMerged: false))

        // Unmute from the card clears the record it drew, in the spelling the write used.
        resolver.unmute(lookup)

        XCTAssertEqual(resolver.state(for: lookup), .none)
        XCTAssertNil(backing.record(account: viewer, identity: reference.identifier))
        XCTAssertFalse(backing.legacyIdentities().contains(reference.identifier))
    }

    /// Only the account-scoped record, no legacy entry: the same card read must still find it.
    func testAMixedCaseRepositoryTimesMuteIsFoundAndEndedByTheCard() {
        let (backing, _) = store()
        let reference = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42)
        backing.set(PRMuteRecord.hours(2, from: t0), account: viewer, identity: reference.identifier)
        let resolver = PRMuteResolver(store: backing, account: viewer)
        let lookup = ActivityMuteLookup.identity(ledger: reference.identifier.lowercased(), matched: reference)

        XCTAssertEqual(resolver.state(for: lookup), .until(at(7200)))
        XCTAssertEqual(resolver.state(for: lookup.lowercased()), .none,
                       "a record written with capitals must not also answer the lower-cased key")

        resolver.unmute(lookup)

        XCTAssertEqual(resolver.state(for: lookup), .none)
    }

    /// A pull request the monitor no longer holds has no reference to offer; the ledger's identity is
    /// what is left, and it must still be used rather than a guess.
    func testACardWithoutAMatchedPullRequestKeepsTheLedgerIdentity() {
        XCTAssertEqual(ActivityMuteLookup.identity(ledger: "sampleorg/sampleorg#42", matched: nil), "sampleorg/sampleorg#42")
    }

    func testALegacyRecordKeepsWinningAfterANewRecordExpires() {
        let (backing, defaults) = store()
        defaults.set(["sampleorg/sampleorg#5"], forKey: UserDefaultsPRMuteStore.legacyKey)
        backing.set(PRMuteRecord.hours(1, from: t0), account: viewer, identity: "sampleorg/sampleorg#5")
        let resolver = PRMuteResolver(store: backing, account: viewer)
        XCTAssertEqual(resolver.state(for: "sampleorg/sampleorg#5"), .legacyIndefinite)
        XCTAssertTrue(PRMutePolicy.isMuted(resolver.state(for: "sampleorg/sampleorg#5"),
                                           at: at(86_400), prMerged: false))
    }

    /// Same host, same node ID, same login, endpoints differing only by the case of the last character:
    /// a login-keyed (and lowercased) store would fold them into one dictionary, so the second write
    /// would silently replace the first. Keying on the identity digest keeps both records apart.
    func testMuteRecordsOfSameHostCaseDifferentPathsStaySeparate() {
        let (backing, _) = store()
        let lower = account(nodeID: "U_SAME", endpoint: "https://host/x/aaa")
        let upper = account(nodeID: "U_SAME", endpoint: "https://host/x/aaG")

        XCTAssertEqual(
            Data(lower.endpoint.utf8).base64EncodedString().lowercased(),
            Data(upper.endpoint.utf8).base64EncodedString().lowercased(),
            "Precondition: a lowercased Base64 or login-derived key would treat these as one account"
        )
        XCTAssertNotEqual(UserDefaultsPRMuteStore.key(for: lower), UserDefaultsPRMuteStore.key(for: upper))
        XCTAssertNotEqual(
            UserDefaultsPRMuteStore.key(for: lower).lowercased(),
            UserDefaultsPRMuteStore.key(for: upper).lowercased(),
            "The defaults key must stay distinct after case-folding"
        )

        backing.set(PRMuteRecord.hours(2, from: t0), account: lower, identity: "sampleorg/sampleorg#42")
        backing.set(PRMuteRecord(horizon: .untilMerged), account: upper, identity: "sampleorg/sampleorg#42")

        XCTAssertEqual(PRMuteResolver(store: backing, account: lower).state(for: "sampleorg/sampleorg#42"),
                       .until(at(7200)),
                       "The lower-case-path account keeps its own horizon")
        XCTAssertEqual(PRMuteResolver(store: backing, account: upper).state(for: "sampleorg/sampleorg#42"),
                       .untilMerged)

        PRMuteResolver(store: backing, account: lower).unmute("sampleorg/sampleorg#42")

        XCTAssertEqual(PRMuteResolver(store: backing, account: lower).state(for: "sampleorg/sampleorg#42"), .none)
        XCTAssertEqual(PRMuteResolver(store: backing, account: upper).state(for: "sampleorg/sampleorg#42"),
                       .untilMerged,
                       "Clearing one endpoint's record must not touch the other's")
    }

    /// Before the viewer identity resolves there is no account to attribute a new record to. The legacy
    /// entry still reads as muted and can still be cleared, but no account's record is read or written —
    /// otherwise the app would have to guess whose record it is looking at.
    func testAnUnresolvedAccountReadsAndClearsOnlyTheLegacyRecord() {
        let (backing, defaults) = store()
        defaults.set(["sampleorg/sampleorg#42"], forKey: UserDefaultsPRMuteStore.legacyKey)
        backing.set(PRMuteRecord.hours(2, from: t0), account: viewer, identity: "sampleorg/sampleorg#9")

        let unresolved = PRMuteResolver(store: backing, account: nil)

        XCTAssertEqual(unresolved.state(for: "sampleorg/sampleorg#42"), .legacyIndefinite)
        XCTAssertEqual(unresolved.state(for: "sampleorg/sampleorg#7"), .none)
        XCTAssertEqual(unresolved.state(for: "sampleorg/sampleorg#9"), .none,
                       "An unresolved account must not claim another account's record")

        unresolved.unmute("sampleorg/sampleorg#42")

        XCTAssertEqual(unresolved.state(for: "sampleorg/sampleorg#42"), .none)
        XCTAssertFalse(backing.legacyIdentities().contains("sampleorg/sampleorg#42"))
        XCTAssertEqual(PRMuteResolver(store: backing, account: viewer).state(for: "sampleorg/sampleorg#9"),
                       .until(at(7200)),
                       "Clearing the legacy entry with no identity must not touch an account's record")
    }
}
