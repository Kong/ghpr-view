import XCTest
@testable import PRDashboard

/// The detail join: the REST Actions job adds detail to the GraphQL rollup entry it provably belongs
/// to, and nothing else.
///
/// The failures worth guarding are all silent: a same-named job from a different workflow, a job read
/// for the previous head, a job whose URL does not name a check run. Each of them produces a page
/// that looks completely normal and describes one check with another's data.
final class SavedViewDetailJoinTests: XCTestCase {
    private nonisolated func entry(
        _ name: String, databaseID: Int? = nil, head: String? = "head-a", url: URL? = nil
    ) -> MonitorCheckRun {
        MonitorCheckRun(
            id: "graphql-\(name)", origin: .checkRun, name: name, workflowName: nil,
            runID: nil, runAttempt: nil, headOID: head, status: "COMPLETED", conclusion: "FAILURE",
            url: url, startedAt: nil, completedAt: nil, isRequired: true, databaseID: databaseID
        )
    }

    private nonisolated func job(
        _ name: String, databaseID: Int? = nil, head: String? = "head-a", url: URL? = nil,
        runAttempt: Int = 1
    ) -> MonitorCheckRun {
        MonitorCheckRun(
            id: "job-\(name)", origin: .actionsJob, name: name, workflowName: "CI",
            runID: "1", runAttempt: runAttempt, headOID: head, status: "completed", conclusion: "failure",
            url: url, startedAt: nil, completedAt: nil, databaseID: databaseID
        )
    }

    func testAMatchedJobFillsTheLinkTheRollupLeftEmpty() {
        let jobURL = URL(string: "https://github.com/SampleOrg/sampleorg/runs/77")!
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("unit", databaseID: 4242)],
            jobs: [job("unit", databaseID: 4242, url: jobURL)]
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].url, jobURL, "the job's link fills a gap the rollup left")
        XCTAssertEqual(rows[0].name, "unit")
        XCTAssertEqual(rows[0].status, "FAILURE", "the rollup's verdict is what is reported")
    }

    /// The rollup's own link is what a reader expects to follow. A job link is a fallback, not a
    /// correction.
    func testTheRollupsOwnLinkWins() {
        let rollupURL = URL(string: "https://github.com/SampleOrg/sampleorg/pull/7/checks")!
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("unit", databaseID: 4242, url: rollupURL)],
            jobs: [job("unit", databaseID: 4242, url: URL(string: "https://example.com/other")!)]
        )
        XCTAssertEqual(rows[0].url, rollupURL)
    }

    /// Names are shared across workflows all the time; the id is the identity.
    func testAJobWithTheSameNameButAnotherIdIsNotJoined() {
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("build", databaseID: 100)],
            jobs: [job("build", databaseID: 200, url: URL(string: "https://github.com/x/runs/1")!)]
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].name, "build")
        XCTAssertNil(rows[0].url, "a same-named job from another check run contributes nothing")
    }

    /// A job whose `check_run_url` was missing or unparseable has no identity to match on. Its `id`
    /// is an Actions job id, which is a different number, so there is no fallback.
    func testAJobWithoutACheckRunIdIsNotJoined() {
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("unit", databaseID: 4242)],
            jobs: [job("unit", databaseID: nil, url: URL(string: "https://github.com/x/runs/1")!)]
        )
        XCTAssertNil(rows[0].url)
    }

    /// A job read for the previous head describes a check that has since been replaced. Its status
    /// and its link are not this head's.
    func testAJobFromAnotherHeadIsNotJoined() {
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("unit", databaseID: 4242, head: "head-b")],
            jobs: [job("unit", databaseID: 4242, head: "head-a", url: URL(string: "https://github.com/x/runs/1")!)]
        )
        XCTAssertNil(rows[0].url)
    }

    /// Unknown heads are not the same head: both sides must be known and equal.
    func testAnUnknownHeadOnEitherSideIsNotAMatch() {
        for (entryHead, jobHead) in [(nil, "head-a"), ("head-a", nil), (nil, nil), ("", "head-a"), ("head-a", "")] as [(String?, String?)] {
            let rows = SavedViewDetailJoin.checks(
                rollup: [entry("unit", databaseID: 4242, head: entryHead)],
                jobs: [job("unit", databaseID: 4242, head: jobHead, url: URL(string: "https://github.com/x/runs/1")!)]
            )
            XCTAssertNil(rows[0].url, "entry head \(String(describing: entryHead)), job head \(String(describing: jobHead))")
        }
    }

    /// A third-party check run has no Actions job at all. It is still a check, and it still shows
    /// what it knows — "no job to join" is not "no check".
    func testAThirdPartyCheckStillAppearsWithNoJobToJoin() {
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("external/lint", databaseID: nil)],
            jobs: [job("unrelated", databaseID: 9, url: URL(string: "https://github.com/x/runs/1")!)]
        )
        XCTAssertEqual(rows.map(\.name), ["external/lint"])
        XCTAssertEqual(rows[0].status, "FAILURE")
    }

    /// A job that matches no rollup entry is dropped. Adding it would put a row in the page that the
    /// engine never evaluated.
    func testAJobThatMatchesNoEntryNeverBecomesARow() {
        let rows = SavedViewDetailJoin.checks(
            rollup: [entry("unit", databaseID: 1)],
            jobs: [
                job("orphan", databaseID: 2, url: URL(string: "https://github.com/x/runs/2")!),
                job("unit", databaseID: 1, url: URL(string: "https://github.com/x/runs/1")!),
            ]
        )
        XCTAssertEqual(rows.map(\.name), ["unit"], "the orphan is not a check the engine saw")
    }

    /// Two jobs for one check run — a re-run — must not silently hand the row one attempt's data.
    /// The entry keeps what the rollup said and gains nothing from the ambiguity.
    func testTwoJobsForOneCheckRunDoNotGuessWhichAttemptDescribesTheCheck() {
        let entry = self.entry("unit", databaseID: 77)
        let first = job("unit", databaseID: 77, url: URL(string: "https://github.com/SampleOrg/sampleorg/runs/1")!, runAttempt: 1)
        let second = job("unit", databaseID: 77, url: URL(string: "https://github.com/SampleOrg/sampleorg/runs/2")!, runAttempt: 2)
        let rows = SavedViewDetailJoin.checks(rollup: [entry], jobs: [first, second])
        XCTAssertEqual(rows.count, 1, "the rollup entry is not duplicated by its jobs")
        XCTAssertNil(rows[0].url, "neither attempt's link is this check's link")
    }

    /// The join trims nothing: the budget is applied once, on the wire, so `total` and `truncated`
    /// describe what existed rather than what survived a first pass.
    func testTheJoinItselfTrimsNothing() {
        let rollup = (1...25).map { entry("check-\($0)", databaseID: $0) }
        let jobs = (1...25).map { job("check-\($0)", databaseID: $0) }
        XCTAssertEqual(SavedViewDetailJoin.checks(rollup: rollup, jobs: jobs).count, 25)
    }

    /// One over the cap: the page shows 20, still reports the real total, and says it was cut.
    func testTheBudgetCutsExactlyOnceAndKeepsTheRealTotal() {
        let rollup = (1...21).map { entry("check-\($0)", databaseID: $0) }
        let page = SavedViewAPIDetailBuilder.detail(
            checks: SavedViewDetailJoin.checks(rollup: rollup, jobs: []), threads: []
        ).checks
        XCTAssertEqual(page.items.count, 20)
        XCTAssertEqual(page.total, 21, "the total counts what existed, not what was kept")
        XCTAssertEqual(page.truncated, true)
    }

    // MARK: - Threads

    private nonisolated func thread(
        path: String?, body: String = "this needs a rename", resolved: Bool = false,
        url: URL? = nil
    ) -> MonitorReviewThread {
        MonitorReviewThread(
            id: "t-\(path ?? "none")",
            isResolved: resolved,
            isOutdated: false,
            path: path,
            line: 12,
            comments: [MonitorThreadComment(
                id: "c1", reviewID: nil, author: "alice", authorNodeID: nil, body: body,
                url: url, createdAt: Date(timeIntervalSince1970: 1_700_000_000), lastEditedAt: nil,
                replyToID: nil, path: path, line: 12
            )]
        )
    }

    /// The row stays — a thread is a fact — and the missing path is an empty string on the wire, not
    /// a placeholder: a consumer slicing paths on "/" would treat "(file unknown)" as a directory.
    func testAThreadWithoutAPathStaysVisibleWithAnEmptyPath() {
        let rows = SavedViewDetailJoin.threads([thread(path: "Sources/a.swift"), thread(path: nil)])
        XCTAssertEqual(rows.map(\.path), ["Sources/a.swift", ""])
        XCTAssertEqual(rows.count, 2, "a missing display field never hides a known thread")
        XCTAssertFalse(rows[0].summary.isEmpty, "the text is what makes the row worth showing")
    }

    /// The thread's root comment URL was already read; the row passes it on rather than dropping it.
    func testAThreadRowCarriesTheRootCommentURLThatWasAlreadyRead() {
        let url = URL(string: "https://github.com/SampleOrg/sampleorg/pull/7#discussion_r1")!
        let rows = SavedViewDetailJoin.threads([thread(path: "a.swift", url: url)])
        XCTAssertEqual(rows[0].url, url)
    }

    func testTheThreadBudgetCutsOnceAndTheSummaryConventionStillHolds() {
        let long = String(repeating: "x", count: 400)
        let all = (1...11).map { _ in thread(path: "a.swift", body: long) }
        XCTAssertEqual(SavedViewDetailJoin.threads(all).count, 11, "the join trims nothing")

        let page = SavedViewAPIDetailBuilder.detail(
            checks: [], threads: SavedViewDetailJoin.threads(all)
        ).threads
        XCTAssertEqual(page.items.count, 10)
        XCTAssertEqual(page.total, 11)
        XCTAssertEqual(page.truncated, true)
        XCTAssertEqual(page.items[0].summary.count, 200, "the ellipsis counts towards the budget")
        XCTAssertTrue(page.items[0].summary.hasSuffix("…"))
    }

    // MARK: - Reading the identity out of the URL

    func testTheCheckRunIdIsTheLastPathComponent() {
        XCTAssertEqual(
            MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/repos/o/r/check-runs/12345")),
            12345
        )
    }

    func testAQueryOrTrailingSlashDoesNotChangeTheIdentity() {
        XCTAssertEqual(
            MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/repos/o/r/check-runs/12345?foo=bar")),
            12345
        )
        XCTAssertEqual(
            MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/repos/o/r/check-runs/12345/")),
            12345
        )
    }

    /// Not-a-number is unknown, never zero: zero would make "this job names no check run" and "this
    /// job matched check run 0" the same state.
    func testAnUnparseableOrMissingUrlIsUnknown() {
        XCTAssertNil(MonitorCheckRun.checkRunDatabaseID(from: nil))
        XCTAssertNil(MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/repos/o/r/check-runs/abc")))
        XCTAssertNil(MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/repos/o/r/check-runs/")))
        XCTAssertNil(MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/")))
    }
}
