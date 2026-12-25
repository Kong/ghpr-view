import XCTest
@testable import PRDashboard

final class InputSuggestionsTests: XCTestCase {
    // MARK: - Ranking

    func testPrefixBeatsContainmentBeatsSubsequence() {
        let candidates = ["gateway-core", "sampleorg-gateway", "gawc", "client"]
        XCTAssertEqual(
            CandidateMatching.ranked("gate", candidates: candidates),
            ["gateway-core", "sampleorg-gateway"],
            "a prefix candidate comes first, a containing one second, and a fuzzy one only when nothing better exists"
        )
        XCTAssertEqual(CandidateMatching.ranked("gwcore", candidates: ["gateway-core"]), ["gateway-core"],
                       "letters in order are enough when nothing matches literally")
        XCTAssertEqual(CandidateMatching.ranked("zzz", candidates: candidates), [])
    }

    func testRankingKeepsTheCallersOrderInsideATier() {
        // The source hands over a sorted list; ranking must not re-sort it alphabetically or the
        // person sees the order change under their cursor.
        let candidates = ["SampleOrg/zeta", "SampleOrg/alpha"]
        XCTAssertEqual(CandidateMatching.ranked("sampleorg", candidates: candidates), candidates)
    }

    func testAnEmptyQueryOffersTheHeadOfTheListAndRespectsTheLimit() {
        XCTAssertEqual(CandidateMatching.ranked("", candidates: ["a", "b", "c"], limit: 2), ["a", "b"])
        XCTAssertEqual(CandidateMatching.ranked("  ", candidates: ["a"], limit: 0), [])
    }

    func testDeduplicationIgnoresCaseAndKeepsTheFirstSpelling() {
        XCTAssertEqual(
            CandidateMatching.deduplicated(["SampleOrg", "sampleorg", " SampleOrg ", "", "acme"]),
            ["SampleOrg", "acme"]
        )
    }

    // MARK: - owner/name

    func testSplittingAndRejoiningKeepsTheStoredSpelling() {
        XCTAssertEqual(RepositoryName.organization(of: "SampleOrg/sampleorg"), "SampleOrg")
        XCTAssertEqual(RepositoryName.name(of: "SampleOrg/sampleorg"), "sampleorg")
        XCTAssertEqual(RepositoryName.joined(organization: "SampleOrg", name: "sampleorg"), "SampleOrg/sampleorg")

        XCTAssertEqual(RepositoryName.organization(of: "  sampleorg  "), "sampleorg",
                       "a half-typed value reads as an organization with no repository yet")
        XCTAssertEqual(RepositoryName.name(of: "sampleorg"), "")
        XCTAssertEqual(RepositoryName.joined(organization: "", name: "sampleorg"), "sampleorg")
        XCTAssertEqual(RepositoryName.joined(organization: "SampleOrg", name: ""), "SampleOrg")
    }

    func testALaterSlashStaysInTheName() {
        // Refusing the third segment is the Store's job; swallowing it here would hide the typo.
        XCTAssertEqual(RepositoryName.organization(of: "SampleOrg/sampleorg/extra"), "SampleOrg")
        XCTAssertEqual(RepositoryName.name(of: "SampleOrg/sampleorg/extra"), "sampleorg/extra")
    }

    // MARK: - Candidate source

    func testOrganizationsComeFromCollectedRepositoriesAndCachedTeams() {
        let source = InputCandidateSource(
            repositories: ["SampleOrg/sampleorg", "sampleorg/client", "acme/alpha", "acme/alpha"],
            authors: ["alice"],
            cachedTeams: [.init(org: "zeta", slug: "core")]
        )
        XCTAssertEqual(source.organizations, ["acme", "SampleOrg", "zeta"],
                       "deduplicated case-insensitively and sorted, so the list is stable")
    }

    func testRepositoriesNarrowToOneOrganizationAndNeedOne() {
        let source = InputCandidateSource(repositories: ["SampleOrg/sampleorg", "sampleorg/client", "acme/alpha"])
        XCTAssertEqual(source.repositories(in: "sampleorg"), ["sampleorg/client", "SampleOrg/sampleorg"],
                       "case-insensitive owner match, then the source's own case-insensitive order")
        XCTAssertEqual(source.repositories(in: ""), [],
                       "the parent field has not been answered yet, so the child offers nothing")
        XCTAssertEqual(source.repositories(in: "nobody"), [])
    }

    func testTeamSlugsAndMembersComeFromTheCachedRoster() {
        let source = InputCandidateSource(
            repositories: [],
            authors: ["alice", "bob"],
            cachedTeams: [
                .init(org: "SampleOrg", slug: "gateway-core", logins: ["carol"]),
                .init(org: "SampleOrg", slug: "client", logins: []),
                .init(org: "acme", slug: "gateway-core", logins: ["dave"])
            ]
        )
        XCTAssertEqual(source.teamSlugs(in: "sampleorg"), ["client", "gateway-core"])
        XCTAssertEqual(source.teamSlugs(in: ""), [])
        XCTAssertEqual(
            source.members(inTeamSlug: "gateway-core", organization: "SampleOrg", draftMembers: ["erin"]),
            ["alice", "bob", "carol", "erin"],
            "synced roster, then the draft's own edits, then collected authors — all sorted"
        )
    }

    /// Reviewers are the one login the header rows cannot give: they come from the cache the Views
    /// runtime already evaluates, and they join the same list instead of earning a second one.
    func testReviewersAreOfferedWithAuthorsAndTheCachedRoster() {
        let source = InputCandidateSource(
            authors: ["alice"],
            reviewers: ["bob", "Alice"],
            cachedTeams: [.init(org: "SampleOrg", slug: "core", logins: ["carol"])]
        )
        XCTAssertEqual(
            source.members(inTeamSlug: "core", organization: "SampleOrg"),
            ["Alice", "bob", "carol"],
            "a roster login, a requested/verdict reviewer and an author are one list; the reviewer's spelling wins, as it is the one seen first"
        )
    }
}
