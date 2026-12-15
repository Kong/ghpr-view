import Combine
import XCTest
@testable import PRDashboard

/// Drives `GitHubAPIClient`'s monitor acquisition against a fixture transport and checks
/// the completeness contract: complete reads carry their payload, a head change is
/// reported as `headChanged`, and one source or origin failing never blanks the others.
@MainActor
final class MonitorAcquisitionTests: XCTestCase {
    private var session: URLSession!
    private let viewer = MonitorViewerIdentity(nodeID: "U_VIEWER", login: "octocat", databaseID: 1)
    private let reference = PullRequestReference(owner: "owner", repo: "repo", number: 7)

    override func setUp() {
        super.setUp()
        MonitorAcquisitionFixture.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MonitorAcquisitionFixture.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        MonitorAcquisitionFixture.reset()
        session = nil
        super.tearDown()
    }

    private func makeClient() -> GitHubAPIClient {
        GitHubAPIClient(token: "fixture-token", session: session)
    }

    private func monitoredPR(nodeID: String = "PR_NODE_1") -> MonitoredPR {
        MonitoredPR(
            prNodeID: nodeID,
            reference: reference,
            origins: [.authored],
            discoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastObservedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    func testFollowBeforeFirstPassPublishesOneItemWithMonitoringDisabled() async throws {
        MonitorAcquisitionFixture.reset { request in
            guard MonitorAcquisitionFixture.queryName(request) == "SubscriptionPR" else {
                return MonitorAcquisitionFixture.http(status: 400, body: Data())
            }
            let number = MonitorAcquisitionFixture.variables(request)["number"] as? Int ?? 7
            var node = Self.searchNode(id: "PR_\(number)", number: number)
            node["databaseId"] = 700 + number
            node["createdAt"] = "2023-11-13T22:13:20Z"
            node["author"] = ["login": "alice", "avatarUrl": "https://avatars.githubusercontent.com/u/7"]
            return MonitorAcquisitionFixture.json(["data": [
                "viewer": ["id": "U_VIEWER", "login": "octocat", "databaseId": 1],
                "repository": ["pullRequest": node]
            ]])
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configuration = Configuration.default
        configuration.monitorEnabled = false
        let monitor = PRActivityMonitor(store: PRActivityStore(directoryURL: directory), configuration: configuration)
        let oauth = GitHubOAuthManager(loadSavedAuth: false)
        // Keep local endpoint and proxy preferences out of the fixture transport.
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var overrides = arguments
        overrides["PRDashboard.Configuration"] = try JSONEncoder().encode(configuration)
        defaults.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
        let manager = PRManager(apiClient: makeClient(),
                                notificationManager: NotificationManager(useSystemNotificationCenter: false),
                                oauthManager: oauth, loadKeychainSecrets: false, activityMonitor: monitor)
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let model = PRListViewModel(prManager: manager, oauthManager: oauth,
                                    linkOpener: PRLinkOpener(configurationProvider: { .default }))
        let published = expectation(description: "Follow publishes the PR to the Activity view model")
        let observer = model.$activity.first { $0.pr("PR_7") != nil }.sink { _ in published.fulfill() }
        defer { observer.cancel() }

        try await model.subscribeToPullRequest("https://github.com/owner/repo/pull/7")
        await fulfillment(of: [published], timeout: 2)

        XCTAssertEqual(model.activity.account?.viewerNodeID, viewer.nodeID, "The authenticated viewer owns the subscription")
        XCTAssertEqual(model.activityItemsByPR.map { $0.pr.reference }, [reference], "The followed PR must appear exactly once")
        let row = try XCTUnwrap(model.latestPR(id: 707), "A Follow-only PR must resolve through standard row actions")
        XCTAssertEqual(row.title, "PR 7")
        XCTAssertEqual(row.author, "alice")
        XCTAssertEqual(row.authorAvatarURL?.absoluteString, "https://avatars.githubusercontent.com/u/7")
        let account = try XCTUnwrap(model.activity.account)
        let stored = try PRActivityStore(directoryURL: directory).load(account: account)
        XCTAssertEqual(stored?.monitoredPRs.first?.followedRow?.author, "alice", "The author must survive a restart")
        XCTAssertEqual(model.actionableActivityCount, 0, "Following must not create a reminder")
        XCTAssertFalse(model.activity.isRunning, "Manual Follow must respect the disabled background monitor")

        let legacyReference = PullRequestReference(owner: "owner", repo: "repo", number: 8)
        try monitor.subscribe(.init(prNodeID: "PR_8", reference: legacyReference, title: "PR 8",
                                    url: nil, lifecycle: .open, headOID: nil, updatedAt: Date(), origins: [.explicit]),
                              viewer: viewer)
        let legacy = try XCTUnwrap(monitor.snapshot.pr("PR_8"))
        XCTAssertNil(legacy.followedRow)
        await model.loadFollowedPullRequest(legacy)
        XCTAssertEqual(model.latestPR(id: 708)?.authorAvatarURL?.absoluteString, row.authorAvatarURL?.absoluteString,
                       "An existing subscription must gain its avatar without enabling monitoring")
        let migrated = try PRActivityStore(directoryURL: directory).load(account: account)
        XCTAssertEqual(migrated?.monitoredPRs.first { $0.prNodeID == "PR_8" }?.followedRow?.author, "alice")
    }

    // MARK: - Reviews pagination

    func testReviewsPaginatePastOnePageAndSkipPendingReviews() async {
        MonitorAcquisitionFixture.reset { request in
            let query = MonitorAcquisitionFixture.queryName(request)
            if query == "MonitorSnapshot", MonitorAcquisitionFixture.queryText(request).contains("reviews(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviews": [
                        "nodes": [Self.review(id: "R1", state: "COMMENTED")],
                        "pageInfo": ["hasNextPage": true, "endCursor": "cursor-1"]
                    ],
                    "commits": Self.commits("sha1")
                ])
            }
            if query == "MonitorSnapshotPage" {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviews": [
                        "nodes": [
                            Self.review(id: "R2", state: "PENDING"),
                            Self.review(id: "R3", state: "APPROVED")
                        ],
                        "pageInfo": ["hasNextPage": false, "endCursor": nil]
                    ],
                    "commits": Self.commits("sha1")
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.reviews]
        )

        let reviews = outcome.observations.first?.observation(for: .reviews)
        XCTAssertEqual(reviews?.isComplete, true, "reviews that paginate to the end are a complete source read")
        let stored = reviews?.payload?.reviews ?? []
        XCTAssertEqual(stored.map(\.id), ["R1", "R3"], "the second page is collected and a PENDING review is never stored")
    }

    /// The connection the mapping needs to stop guessing about dismissals has to be **asked for**
    /// and **carried**, or the mapping silently falls back to its weaker reading forever.
    func testReviewsCaptureCarriesGitHubsOwnResolutionOfWhichVerdictsStand() async {
        // The mapping can only stop guessing if the request is actually made, so the outgoing query
        // texts are part of the evidence rather than the fixture's goodwill.
        final class Queries: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
        }
        let queries = Queries()
        MonitorAcquisitionFixture.reset { request in
            let text = MonitorAcquisitionFixture.queryText(request)
            queries.append(text)
            if text.contains("latestOpinionatedReviews") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "latestOpinionatedReviews": [
                        "nodes": [Self.review(id: "R3", state: "APPROVED")],
                        "pageInfo": ["hasNextPage": false]
                    ],
                    "commits": Self.commits("sha1")
                ])
            }
            if text.contains("reviews(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviews": [
                        "nodes": [
                            Self.review(id: "R1", state: "CHANGES_REQUESTED"),
                            Self.review(id: "R2", state: "DISMISSED"),
                        ],
                        "pageInfo": ["hasNextPage": false, "endCursor": nil]
                    ],
                    "commits": Self.commits("sha1")
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()], viewer: viewer, sources: [.reviews]
        )

        let payload = outcome.observations.first?.observation(for: .reviews)?.payload
        XCTAssertEqual(payload?.reviews?.map(\.id), ["R1", "R2"])
        XCTAssertEqual(payload?.latestOpinionatedReviews?.map(\.id), ["R3"],
                       "GitHub resolved the dismissal to a standing approval")
        XCTAssertEqual(outcome.observations.first?.observation(for: .reviews)?.isComplete, true)
        XCTAssertTrue(queries.all.contains { $0.contains("latestOpinionatedReviews") },
                      "the request must ask for the connection; otherwise this capture can never happen")
    }

    /// Two empty OIDs compare equal, so equality alone would accept a response that named no
    /// revision. The head contract in this file is non-empty; the carriage test has to obey it.
    func testTwoEmptyHeadsAreNotTheSameHead() async {
        MonitorAcquisitionFixture.reset { request in
            let text = MonitorAcquisitionFixture.queryText(request)
            if text.contains("latestOpinionatedReviews") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "latestOpinionatedReviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")],
                                                 "pageInfo": ["hasNextPage": false]],
                    "commits": Self.commits("")
                ])
            }
            if text.contains("reviews(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]],
                    "commits": Self.commits("")
                ])
            }
            return Self.headerResponse(head: "")
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()], viewer: viewer, sources: [.reviews]
        )
        let reviews = outcome.observations.first?.observation(for: .reviews)
        XCTAssertEqual(reviews?.isComplete, true)
        XCTAssertNil(reviews?.payload?.latestOpinionatedReviews,
                     "an empty head names no revision, so it cannot vouch for this pass")
    }

    /// The resolution is a separate request precisely so that failing costs only the evidence it
    /// carries. A rejected field must leave the review read complete, with its payload intact.
    func testARejectedResolutionLeavesTheReviewsSourceComplete() async {
        MonitorAcquisitionFixture.reset { request in
            let text = MonitorAcquisitionFixture.queryText(request)
            if text.contains("latestOpinionatedReviews") {
                return MonitorAcquisitionFixture.http(status: 200, body: MonitorAcquisitionFixture.encode([
                    "errors": [["message": "Field 'latestOpinionatedReviews' doesn't exist on type 'PullRequest'"]],
                    "data": ["pr_0": ["pullRequest": [:] as [String: Any]]]
                ]))
            }
            if text.contains("reviews(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviews": [
                        "nodes": [Self.review(id: "R1", state: "APPROVED")],
                        "pageInfo": ["hasNextPage": false, "endCursor": nil]
                    ],
                    "commits": Self.commits("sha1")
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()], viewer: viewer, sources: [.reviews]
        )

        let reviews = outcome.observations.first?.observation(for: .reviews)
        XCTAssertEqual(reviews?.isComplete, true, "the review read finished; the extra field's failure is not its failure")
        XCTAssertEqual(reviews?.payload?.reviews?.map(\.id), ["R1"])
        XCTAssertNil(reviews?.payload?.latestOpinionatedReviews)
    }

    /// A resolution page that continues, a missing `pageInfo`, or no connection at all: none is an
    /// answer, and none may be read as "GitHub says nobody holds a verdict".
    func testAnUnfinishedAbsentOrStaleHeadResolutionIsNotAnEmptyAnswer() async {
        let resolutions: [[String: Any]] = [
            ["latestOpinionatedReviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")],
                                          "pageInfo": ["hasNextPage": true]],
             "commits": Self.commits("sha1")],
            ["latestOpinionatedReviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")]],
             "commits": Self.commits("sha1")],
            ["commits": Self.commits("sha1")],
            // And the head cases: no head at all, or a head that moved between the two requests.
            ["latestOpinionatedReviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")],
                                          "pageInfo": ["hasNextPage": false]]],
            ["latestOpinionatedReviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")],
                                          "pageInfo": ["hasNextPage": false]],
             "commits": Self.commits("sha2")],
        ]
        for resolution in resolutions {
            MonitorAcquisitionFixture.reset { request in
                let text = MonitorAcquisitionFixture.queryText(request)
                if text.contains("latestOpinionatedReviews") {
                    return MonitorAcquisitionFixture.aliasedPullRequest(resolution)
                }
                if text.contains("reviews(first:") {
                    return MonitorAcquisitionFixture.aliasedPullRequest([
                        "reviews": ["nodes": [Self.review(id: "R1", state: "APPROVED")],
                                    "pageInfo": ["hasNextPage": false, "endCursor": nil]],
                        "commits": Self.commits("sha1")
                    ])
                }
                return Self.headerResponse()
            }

            let outcome = await makeClient().fetchMonitorObservations(
                for: [monitoredPR()], viewer: viewer, sources: [.reviews]
            )
            let reviews = outcome.observations.first?.observation(for: .reviews)
            XCTAssertEqual(reviews?.isComplete, true)
            XCTAssertNil(reviews?.payload?.latestOpinionatedReviews,
                         "\(resolution.keys) is 'not known', never 'nobody holds one'")
        }
    }

    // MARK: - Thread comment pagination

    func testThreadCommentPaginationCollectsRepliesBeyondTheFirstPage() async {
        MonitorAcquisitionFixture.reset { request in
            let query = MonitorAcquisitionFixture.queryName(request)
            let text = MonitorAcquisitionFixture.queryText(request)
            if query == "MonitorSnapshot", text.contains("reviewThreads(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviewThreads": [
                        "nodes": [[
                            "id": "T1",
                            "isResolved": false,
                            "isOutdated": false,
                            "path": "a.swift",
                            "line": 3,
                            "comments": [
                                "nodes": (1...5).map { Self.threadComment(id: "C\($0)") },
                                "pageInfo": ["hasNextPage": true, "endCursor": "thread-cursor"]
                            ]
                        ]],
                        "pageInfo": ["hasNextPage": false, "endCursor": nil]
                    ],
                    "commits": Self.commits("sha1")
                ])
            }
            if query == "MonitorThreadComments" {
                return MonitorAcquisitionFixture.nodeAlias([
                    "id": "T1",
                    "comments": [
                        "nodes": [Self.threadComment(id: "C6"), Self.threadComment(id: "C101")],
                        "pageInfo": ["hasNextPage": false, "endCursor": nil]
                    ]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.reviewThreads]
        )

        let threads = outcome.observations.first?.observation(for: .reviewThreads)
        XCTAssertEqual(threads?.isComplete, true, "thread comment pagination that terminates is a complete source read")
        let commentIDs = threads?.payload?.reviewThreads?.first?.comments.map(\.id) ?? []
        XCTAssertTrue(commentIDs.contains("C6"), "the sixth reply, past the first page, must be collected")
        XCTAssertTrue(commentIDs.contains("C101"), "a reply past the first hundred must be collected")
    }

    // MARK: - Head change

    func testHeadChangeMarksRevisionBoundSourcesIncomplete() async {
        MonitorAcquisitionFixture.reset { request in
            if request.url?.path.contains("/actions/runs") == true {
                return MonitorAcquisitionFixture.http(
                    status: 200,
                    body: MonitorAcquisitionFixture.encode(["total_count": 0, "workflow_runs": []])
                )
            }
            let query = MonitorAcquisitionFixture.queryName(request)
            let text = MonitorAcquisitionFixture.queryText(request)
            if query == "MonitorSnapshot", text.contains("reviews(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviews": ["nodes": [Self.review(id: "R1", state: "COMMENTED")], "pageInfo": ["hasNextPage": false]],
                    "commits": Self.commits("sha2")
                ])
            }
            if query == "MonitorSnapshot", text.contains("reviewThreads(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviewThreads": ["nodes": [], "pageInfo": ["hasNextPage": false]],
                    "commits": Self.commits("sha2")
                ])
            }
            if query == "MonitorSnapshot", text.contains("comments(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "comments": ["nodes": [Self.issueComment(id: "IC1")], "pageInfo": ["hasNextPage": false]]
                ])
            }
            if query == "MonitorStandaloneChecks" {
                return MonitorAcquisitionFixture.repositoryPullRequest(["commits": Self.commits("sha2")])
            }
            return Self.headerResponse(head: "sha1")
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.reviews, .reviewThreads, .conversationComments, .ci]
        )

        let observation = outcome.observations.first
        XCTAssertEqual(
            observation?.observation(for: .reviews)?.incompleteReason?.kind,
            .headChanged,
            "reviews must report the head change"
        )
        XCTAssertEqual(
            observation?.observation(for: .reviewThreads)?.incompleteReason?.kind,
            .headChanged,
            "review threads must report the head change"
        )
        XCTAssertEqual(
            observation?.observation(for: .ci)?.incompleteReason?.kind,
            .headChanged,
            "ci must report the head change"
        )
        XCTAssertEqual(
            observation?.observation(for: .conversationComments)?.isComplete,
            true,
            "conversation comments are not bound to a revision and stay complete"
        )
        XCTAssertEqual(
            observation?.observation(for: .conversationComments)?.payload?.conversationComments?.map(\.id),
            ["IC1"],
            "the conversation comments payload must be kept"
        )
    }

    // MARK: - Discovery cursor isolation

    func testDiscoveryMissingCursorMarksOnlyThatOriginIncomplete() async throws {
        MonitorAcquisitionFixture.reset { request in
            if MonitorAcquisitionFixture.queryName(request) == "MonitorViewerIdentity" {
                return MonitorAcquisitionFixture.json([
                    "data": ["viewer": ["id": "VIEWER", "login": "viewer", "databaseId": 1]]
                ])
            }
            let variables = MonitorAcquisitionFixture.variables(request)
            let query = variables["q"] as? String ?? ""
            if query.contains(" author:") {
                return Self.searchResponse(nodes: [Self.searchNode(id: "PR_A", number: 1)], hasNextPage: true, endCursor: nil)
            }
            return Self.searchResponse(nodes: [Self.searchNode(id: "PR_B", number: 2)], hasNextPage: false, endCursor: nil)
        }

        let outcome = try await makeClient().fetchMonitorDiscovery(scope: .all)
        let authored = outcome.coverage.queries.first { $0.origin == .authored }
        let reviewed = outcome.coverage.queries.first { $0.origin == .reviewed }

        XCTAssertEqual(authored?.isComplete, false, "an origin whose page reports more results but no cursor is incomplete")
        XCTAssertEqual(authored?.incompleteReason?.kind, .missingCursor)
        XCTAssertEqual(reviewed?.isComplete, true, "the other origin must stay complete when one origin has a bad cursor")
    }

    // MARK: - CI isolation and identity

    func testRESTJobFailureIsolatesOnlyTheCISource() async {
        MonitorAcquisitionFixture.reset { request in
            if request.url?.path.contains("/actions/runs") == true {
                return MonitorAcquisitionFixture.http(status: 500, body: Data())
            }
            let text = MonitorAcquisitionFixture.queryText(request)
            if text.contains("comments(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "comments": ["nodes": [Self.issueComment(id: "C1")], "pageInfo": ["hasNextPage": false]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.conversationComments, .ci]
        )

        let observation = outcome.observations.first
        XCTAssertEqual(observation?.observation(for: .ci)?.isComplete, false, "a failing runs endpoint must mark the CI source incomplete")
        XCTAssertEqual(
            observation?.observation(for: .conversationComments)?.isComplete,
            true,
            "the conversation comments source must stay complete when the CI source fails"
        )
        XCTAssertEqual(
            observation?.observation(for: .conversationComments)?.payload?.conversationComments?.map(\.id),
            ["C1"],
            "the unaffected source keeps its payload"
        )
    }

    func testCIAcquisitionCollectsActionsJobsAndStandaloneChecks() async {
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["contexts": [
                            "nodes": [
                                Self.standaloneCheck(),
                                Self.workflowBackedCheck()
                            ],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let checks = outcome.observations.first?.observation(for: .ci)?.payload?.ci?.checks ?? []
        let job = checks.first { $0.origin == .actionsJob }
        XCTAssertEqual(job?.runID, "555", "an Actions job keeps its workflow run id")
        XCTAssertEqual(job?.runAttempt, 2, "an Actions job keeps the attempt it ran in")
        XCTAssertEqual(job?.headOID, "sha1", "an Actions job is keyed to the captured head")
        XCTAssertTrue(checks.contains { $0.origin == .checkRun && $0.id == "check-900" }, "a standalone check keeps its own identity")
        XCTAssertFalse(
            checks.contains { $0.id == "check-901" },
            "a check that belongs to a workflow run is not duplicated as a standalone check"
        )
    }

    func testReviewRequestsAvoidOrgScopedTeamFieldsAndStillDetectTheViewer() async {
        var queries: [String] = []
        MonitorAcquisitionFixture.reset { request in
            let text = MonitorAcquisitionFixture.queryText(request)
            if !text.isEmpty { queries.append(text) }
            let query = MonitorAcquisitionFixture.queryName(request)
            if query == "MonitorSnapshot", text.contains("reviewRequests(first:") {
                return MonitorAcquisitionFixture.aliasedPullRequest([
                    "reviewRequests": [
                        "nodes": [
                            [
                                "id": "RR1",
                                "requestedReviewer": [
                                    "__typename": "User",
                                    "id": "U_VIEWER",
                                    "login": "octocat"
                                ]
                            ],
                            [
                                "id": "RR2",
                                "requestedReviewer": ["__typename": "Team"]
                            ]
                        ],
                        "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]
                    ]
                ])
            }
            if query == "MonitorReviewRequestedEvents" {
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "timelineItems": [
                        "nodes": [
                            [
                                "id": "E1",
                                "createdAt": "2023-11-14T22:00:00Z",
                                "requestedReviewer": [
                                    "__typename": "User",
                                    "id": "U_VIEWER",
                                    "login": "octocat"
                                ]
                            ],
                            [
                                "id": "E2",
                                "createdAt": "2023-11-14T22:01:00Z",
                                "requestedReviewer": ["__typename": "Team"]
                            ]
                        ],
                        "pageInfo": ["hasPreviousPage": false, "startCursor": NSNull()]
                    ]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.reviewRequests]
        )

        let observation = outcome.observations.first?.observation(for: .reviewRequests)
        XCTAssertEqual(observation?.isComplete, true, "review requests must complete without read:org")
        XCTAssertFalse(
            queries.contains { $0.contains("on Team") },
            "review request queries must not select Team fields that require read:org"
        )
        XCTAssertTrue(
            queries.contains { $0.contains("reviewRequests(first:") && $0.contains("__typename") && $0.contains("on User") },
            "the list query still identifies a user reviewer"
        )
        XCTAssertTrue(
            queries.contains { $0.contains("REVIEW_REQUESTED_EVENT") && !$0.contains("on Team") },
            "the timeline query must use the same org-safe reviewer selection"
        )
        let requests = observation?.payload?.reviewRequests?.requests ?? []
        XCTAssertEqual(requests.map(\.id), ["RR1", "RR2"])
        XCTAssertEqual(requests.map(\.targetType), [.user, .team])
        XCTAssertEqual(requests.map(\.isViewer), [true, false], "only the viewer's own user request is actionable")
        let events = observation?.payload?.reviewRequests?.events ?? []
        XCTAssertEqual(events.map(\.id), ["E1", "E2"])
        XCTAssertEqual(events.map(\.targetType), [.user, .team])
        XCTAssertEqual(events.map(\.isViewer), [true, false])
    }


    // MARK: - Rollup evaluation input

    /// Saved Views judges requiredness from the rollup only. The rollup therefore has to
    /// carry it for both node types, and a check that belongs to a workflow run must stay
    /// in the evaluation array even though `checks` keeps its old shape.
    func testRollupEvaluationCarriesRequirednessForCheckRunsAndStatusContexts() async {
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["contexts": [
                            "nodes": [
                                Self.requiredStandaloneCheck(),
                                Self.optionalWorkflowBackedCheck(),
                                Self.requiredStatusContext()
                            ],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true)
        let checks = ci?.payload?.ci?.checks ?? []
        XCTAssertFalse(checks.contains { $0.id == "check-901" }, "the existing checks array still leaves workflow-backed runs to the jobs read")

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.prNodeID, "PR_NODE_1")
        XCTAssertNil(capture?.incompleteReason, "a rollup read with isRequired is a complete capture")
        let evaluation = capture?.evaluationChecks
        XCTAssertEqual(evaluation?.count, 3, "every rollup context is evaluation input, workflow-backed runs included")
        XCTAssertTrue(
            (evaluation ?? []).allSatisfy { $0.isRequired != nil },
            "a rollup captured with isRequired never reports unknown requiredness"
        )
        let lint = evaluation?.first { $0.id == "check-900" }
        XCTAssertEqual(lint?.isRequired, true)
        XCTAssertEqual(lint?.databaseID, 900, "the REST check run id is kept as the join key")
        let build = evaluation?.first { $0.id == "check-901" }
        XCTAssertEqual(build?.isRequired, false, "an optional workflow-backed check is not dropped from evaluation")
        XCTAssertEqual(build?.databaseID, 901)
        let context = evaluation?.first { $0.origin == .statusContext }
        XCTAssertEqual(context?.isRequired, true)
        XCTAssertEqual(context?.name, "ci/legacy")
    }

    func testRollupQueryAsksBothTypesForRequirednessWithThePRNumber() async {
        var seen: [String] = []
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                seen.append(MonitorAcquisitionFixture.queryText(request))
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["contexts": [
                            "nodes": [Self.requiredStandaloneCheck()],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        _ = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let query = seen.last ?? ""
        XCTAssertEqual(
            query.components(separatedBy: "isRequired(pullRequestNumber: $number)").count - 1,
            2,
            "CheckRun and StatusContext both need their own requiredness"
        )
        XCTAssertTrue(query.contains("databaseId"), "the REST join key is selected from the rollup")
    }

    /// A rejected `isRequired` must not be read as "nothing here is required": the
    /// downgraded re-query is reported as an incomplete CI source with its own reason.
    func testRollupRejectingRequirednessReportsItInsteadOfAssumingUnknownMeansOptional() async {
        var rollupQueries: [String] = []
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                let text = MonitorAcquisitionFixture.queryText(request)
                rollupQueries.append(text)
                if text.contains("isRequired") {
                    return MonitorAcquisitionFixture.http(status: 200, body: MonitorAcquisitionFixture.encode([
                        "errors": [[
                            "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                            "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit",
                                     "statusCheckRollup", "contexts", "nodes", 0, "isRequired"]
                        ]]
                    ]))
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["contexts": [
                            "nodes": [
                                ["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]
                            ],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(
            rollupQueries.map { $0.contains("isRequired") },
            [false, true, false],
            "the monitor's own read, the capture read, then exactly one downgraded page re-query"
        )
        XCTAssertFalse(rollupQueries.first?.contains("isRequired") == true, "the monitor's read keeps its old selection")
        XCTAssertFalse(rollupQueries.last?.contains("isRequired") == true, "the re-query must not ask for the rejected field")

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true, "a rejected isRequired field must not cost the monitor its CI write")
        XCTAssertEqual(
            ci?.payload?.ci?.checks.contains { $0.id == "check-900" },
            true,
            "the checks from the re-read are still committed for events and checkpoints"
        )

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.incompleteReason?.kind, .requirednessUnavailable, "Saved Views is told requiredness is unknown")
        XCTAssertEqual(capture?.evaluationChecks.count, 1, "the checks themselves are still handed to evaluation")
        XCTAssertNil(capture?.evaluationChecks.first?.isRequired, "a page read without the field carries no requiredness")
    }

    /// Regression: one entry on the page is a required failure, another entry of the same
    /// page hits the field error. The monitor must keep both, evaluation must keep the
    /// failure and say requiredness is unavailable.
    func testFieldErrorOnOneEntryKeepsTheRestOfThePageForBothReaders() async {
        var rollupQueries: [String] = []
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                let text = MonitorAcquisitionFixture.queryText(request)
                rollupQueries.append(text)
                if text.contains("isRequired") {
                    // Partial data: the required failure survived, the second entry did not.
                    return MonitorAcquisitionFixture.repositoryPullRequest([
                        "commits": ["nodes": [["commit": [
                            "oid": "sha1",
                            "statusCheckRollup": [
                                "state": "FAILURE",
                                "contexts": [
                                    "nodes": [
                                        Self.requiredStandaloneCheck(),
                                        NSNull()
                                    ],
                                    "pageInfo": ["hasNextPage": false, "endCursor": nil]
                                ]
                            ]
                        ]]]]
                    ], errors: [[
                        "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                        "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit", "statusCheckRollup", "contexts", "nodes", 1, "isRequired"]
                    ]])
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": [
                            "state": "FAILURE",
                            "contexts": [
                                "nodes": [
                                    ["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"],
                                    ["__typename": "CheckRun", "id": "902", "name": "unit", "status": "COMPLETED", "conclusion": "FAILURE"]
                                ],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]
                        ]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(
            rollupQueries.map { $0.contains("isRequired") },
            [false, true, false],
            "the rejected field costs exactly one re-read on top of the monitor's own read"
        )
        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true)
        let monitorChecks = ci?.payload?.ci?.checks ?? []
        XCTAssertTrue(monitorChecks.contains { $0.id == "check-900" && $0.conclusion == "FAILURE" })
        XCTAssertTrue(monitorChecks.contains { $0.id == "check-902" }, "the entry whose field errored is still committed")

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.incompleteReason?.kind, .requirednessUnavailable)
        let evaluation = capture?.evaluationChecks ?? []
        XCTAssertEqual(Set(evaluation.map(\.id)), ["check-900", "check-902"])
        XCTAssertEqual(evaluation.first { $0.id == "check-900" }?.isRequired, true, "the confirmed required flag from the partial read survives")
        XCTAssertNil(evaluation.first { $0.id == "check-902" }?.isRequired, "the entry that errored carries no requiredness")
    }

    /// Regression: the same field error must not change what the monitor records, and it
    /// must not reorder them either — whichever entry happens to be the one that errored.
    func testRejectedRequirednessLeavesTheMonitorPayloadUnchanged() async {
        let firstCheck: [String: Any] = [
            "__typename": "CheckRun", "id": "900", "name": "lint",
            "status": "COMPLETED", "conclusion": "FAILURE"
        ]
        let secondCheck: [String: Any] = [
            "__typename": "CheckRun", "id": "902", "name": "unit",
            "status": "COMPLETED", "conclusion": "FAILURE"
        ]

        func run(errorOnIndex: Int?) async -> (checks: [MonitorCheckRun], capture: MonitorCICapture?) {
            MonitorAcquisitionFixture.reset { request in
                let path = request.url?.path ?? ""
                if path.contains("/actions/runs"), path.contains("/jobs") {
                    return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
                }
                if path.contains("/actions/runs") {
                    return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
                }
                if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                    let asksForRequiredness = MonitorAcquisitionFixture.queryText(request).contains("isRequired")
                    if let errorOnIndex, asksForRequiredness {
                        // Partial data: the errored entry comes back null, the other survives.
                        let nodes: [Any] = errorOnIndex == 0 ? [NSNull(), secondCheck] : [firstCheck, NSNull()]
                        return MonitorAcquisitionFixture.repositoryPullRequest([
                            "commits": ["nodes": [["commit": [
                                "oid": "sha1",
                                "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                    "nodes": nodes,
                                    "pageInfo": ["hasNextPage": false, "endCursor": nil]
                                ]]
                            ]]]]
                        ], errors: [[
                            "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                            "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit",
                                     "statusCheckRollup", "contexts", "nodes", errorOnIndex, "isRequired"]
                        ]])
                    }
                    return MonitorAcquisitionFixture.repositoryPullRequest([
                        "commits": ["nodes": [["commit": [
                            "oid": "sha1",
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [firstCheck, secondCheck],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]]
                        ]]]]
                    ])
                }
                return Self.headerResponse()
            }

            let outcome = await makeClient().fetchMonitorObservations(
                for: [monitoredPR()],
                viewer: viewer,
                sources: [.ci]
            )
            return (
                outcome.observations.first?.observation(for: .ci)?.payload?.ci?.checks ?? [],
                outcome.captures.first
            )
        }

        let clean = await run(errorOnIndex: nil)
        XCTAssertNil(clean.capture?.incompleteReason)

        for index in [0, 1] {
            let rejected = await run(errorOnIndex: index)
            XCTAssertEqual(
                rejected.checks.map(\.id),
                clean.checks.map(\.id),
                "the monitor records the same checks and the same order when entry \(index) errored"
            )
            XCTAssertEqual(rejected.checks.map(\.conclusion), clean.checks.map(\.conclusion))
            XCTAssertEqual(rejected.capture?.incompleteReason?.kind, .requirednessUnavailable)
            XCTAssertEqual(
                rejected.capture?.evaluationChecks.map(\.id),
                clean.capture?.evaluationChecks.map(\.id),
                "evaluation sees the same entries in the same order"
            )
        }
    }

    // MARK: - Merge-relevant header fields

    func testHeaderCaptureCarriesMergeableStateAndReviewDecision() async {
        MonitorAcquisitionFixture.reset { _ in
            MonitorAcquisitionFixture.aliasedPullRequest([
                "id": "PR_NODE_1",
                "state": "OPEN",
                "isDraft": false,
                "title": "Add feature",
                "url": "https://github.com/owner/repo/pull/7",
                "baseRefName": "main",
                "headRefName": "feature",
                "updatedAt": "2023-11-14T22:13:20Z",
                "headRefOid": "sha1",
                "mergeable": "CONFLICTING",
                "mergeStateStatus": "DIRTY",
                "reviewDecision": "CHANGES_REQUESTED",
                "repository": ["isArchived": false],
                "commits": Self.commits("sha1")
            ])
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.header]
        )

        let header = outcome.observations.first?.observation(for: .header)?.payload?.header
        XCTAssertEqual(header?.mergeable, "CONFLICTING")
        XCTAssertEqual(header?.mergeStateStatus, "DIRTY")
        XCTAssertEqual(header?.reviewDecision, "CHANGES_REQUESTED")
        XCTAssertEqual(header?.headRefOID, "sha1")
        XCTAssertEqual(header?.headOID, "sha1", "the commit-derived head stays separate from the branch-reported one")
    }

    /// `reviewDecision` is null for a PR nobody has decided on; that is a real answer and
    /// must not turn the header into an incomplete source.
    func testHeaderWithoutMergeOrReviewFieldsStaysComplete() async {
        MonitorAcquisitionFixture.reset { _ in Self.headerResponse() }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.header]
        )

        let observation = outcome.observations.first?.observation(for: .header)
        XCTAssertEqual(observation?.isComplete, true)
        XCTAssertNil(observation?.payload?.header?.reviewDecision)
        XCTAssertNil(observation?.payload?.header?.mergeStateStatus)
        XCTAssertNil(observation?.payload?.header?.mergeable)
    }

    /// The Saved Views read failing must not cost the monitor its CI write: the monitor
    /// falls back to the query it has always sent.
    func testEvaluationReadFailureLeavesTheMonitorCISourceComplete() async {
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                if MonitorAcquisitionFixture.queryText(request).contains("isRequired") {
                    return MonitorAcquisitionFixture.http(status: 500, body: Data("boom".utf8))
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true, "the monitor's own query still succeeded")
        XCTAssertTrue(ci?.payload?.ci?.checks.contains { $0.origin == .actionsJob } == true, "the REST jobs are kept")
        XCTAssertTrue(ci?.payload?.ci?.checks.contains { $0.id == "check-900" } == true)

        let capture = outcome.captures.first
        XCTAssertNotNil(capture, "the evaluation keeps what it has instead of vanishing")
        XCTAssertEqual(capture?.incompleteReason?.kind, .httpError, "Saved Views is told why its own read is incomplete")
    }

    /// When even the fallback fails, the monitor reports what it always reported, and the
    /// evaluation still carries the partial entries the first read confirmed.
    func testBothRollupReadsFailingKeepsTheEvaluationPartial() async {
        var rollupQueries = 0
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                rollupQueries += 1
                let asksForRequiredness = MonitorAcquisitionFixture.queryText(request).contains("isRequired")
                if asksForRequiredness {
                    return MonitorAcquisitionFixture.repositoryPullRequest([
                        "commits": ["nodes": [["commit": [
                            "oid": "sha1",
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [Self.requiredStandaloneCheck(), NSNull()],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]]
                        ]]]]
                    ], errors: [[
                        "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                        "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit",
                                 "statusCheckRollup", "contexts", "nodes", 1, "isRequired"]
                    ]])
                }
                // The monitor's own read is the first request and still succeeds; only the
                // capture's downgraded page re-read fails.
                if rollupQueries == 1 {
                    return MonitorAcquisitionFixture.repositoryPullRequest([
                        "commits": ["nodes": [["commit": [
                            "oid": "sha1",
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]]
                        ]]]]
                    ])
                }
                return MonitorAcquisitionFixture.http(status: 503, body: Data("unavailable".utf8))
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true, "the monitor's own read succeeded, so its source is complete")
        XCTAssertEqual(ci?.payload?.ci?.checks.contains { $0.id == "check-900" }, true)

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.incompleteReason?.kind, .httpError, "the failing re-read is what Saved Views is told about")
        XCTAssertEqual(capture?.requirednessUnavailable, true)
        XCTAssertEqual(capture?.evaluationChecks.count, 1, "the entry the partial read confirmed is kept")
        XCTAssertEqual(capture?.evaluationChecks.first?.isRequired, true)
        XCTAssertEqual(capture?.headOID, "sha1")
        XCTAssertEqual(rollupQueries, 3)
    }

    /// Pages are joined only while they describe the captured head. A page that moved on
    /// discards the cross-revision result instead of merging two commits.
    func testPaginationThatCrossesHeadsDiscardsTheCapture() async {
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                if MonitorAcquisitionFixture.variables(request)["cursor"] != nil {
                    return MonitorAcquisitionFixture.repositoryPullRequest([
                        "commits": ["nodes": [["commit": [
                            "oid": "sha2",
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [["__typename": "CheckRun", "id": "901", "name": "second", "status": "COMPLETED", "conclusion": "FAILURE", "isRequired": true]],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]]
                        ]]]]
                    ])
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [["__typename": "CheckRun", "id": "900", "name": "first", "status": "COMPLETED", "conclusion": "FAILURE", "isRequired": true]],
                            "pageInfo": ["hasNextPage": true, "endCursor": "CUR1"]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse(head: "sha1")
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertNil(outcome.captures.first, "a capture never mixes two commits")
        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, false)
        XCTAssertEqual(ci?.incompleteReason?.kind, .headChanged)
    }

    /// REST detail failing must not cost Saved Views the rollup it already read.
    func testRESTJobFailureKeepsTheRollupCapture() async {
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 500, body: Data("boom".utf8))
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [Self.requiredStandaloneCheck()],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, false, "the monitor still reports its CI source as incomplete")
        XCTAssertNil(ci?.payload)

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.headOID, "sha1")
        XCTAssertEqual(capture?.rollupState, "FAILURE")
        XCTAssertEqual(capture?.evaluationChecks.map(\.id), ["check-900"])
        XCTAssertEqual(capture?.evaluationChecks.first?.isRequired, true)
        XCTAssertNil(capture?.incompleteReason, "the rollup read itself was complete")
    }

    /// A downgraded re-read that lands on a different commit must invalidate the page,
    /// even when the partial main read already reported a head of its own.
    func testDowngradedPageOnAnotherHeadInvalidatesThePage() async {
        var nonRequirednessReads = 0
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                let asksForRequiredness = MonitorAcquisitionFixture.queryText(request).contains("isRequired")
                if !asksForRequiredness {
                    nonRequirednessReads += 1
                    // The monitor's own read sees the captured head; the page re-read ran
                    // after the branch moved on.
                    let oid = nonRequirednessReads == 1 ? "sha1" : "sha2"
                    return MonitorAcquisitionFixture.repositoryPullRequest([
                        "commits": ["nodes": [["commit": [
                            "oid": oid,
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]]
                        ]]]]
                    ])
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"], NSNull()],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ], errors: [[
                    "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                    "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit",
                             "statusCheckRollup", "contexts", "nodes", 1, "isRequired"]
                ]])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertNil(outcome.captures.first, "a page whose re-read moved to sha2 cannot describe sha1")
        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true, "the monitor's own read still completed on sha1")

        _ = nonRequirednessReads
    }

    /// When the budget runs out before the capture read, the monitor's own result stays
    /// whole and Saved Views is told the capture is missing because of the rate limit.
    func testBudgetExhaustedBeforeTheCaptureReadKeepsTheMonitorResult() async {
        var rollupQueries = 0
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            let lowBudget = [
                "X-RateLimit-Limit": "5000",
                "X-RateLimit-Remaining": "5",
                "X-RateLimit-Reset": "\(Int(Date().timeIntervalSince1970) + 3600)"
            ]
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody(), headers: lowBudget)
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody(), headers: lowBudget)
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                rollupQueries += 1
                let body = MonitorAcquisitionFixture.encode(["data": ["repository": ["pullRequest": [
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ]]]])
                return MonitorAcquisitionFixture.http(status: 200, body: body, headers: lowBudget)
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(rollupQueries, 1, "the capture read is not sent without headroom")
        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true, "the monitor read finished before the budget ran out")
        XCTAssertEqual(ci?.payload?.ci?.checks.contains { $0.id == "check-900" }, true)

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.incompleteReason?.kind, .rateLimited)
        XCTAssertEqual(capture?.evaluationChecks.isEmpty, true, "nothing was read for evaluation")
        XCTAssertEqual(capture?.headOID, "sha1", "the capture still points at the revision the monitor read")
    }

    /// The two readers are independent in both directions: a monitor read that fails on
    /// something other than the budget still lets Saved Views collect its own result.
    func testMonitorReadFailureStillCollectsTheCapture() async {
        var rollupQueries: [String] = []
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                let text = MonitorAcquisitionFixture.queryText(request)
                rollupQueries.append(text)
                if !text.contains("isRequired") {
                    return MonitorAcquisitionFixture.http(status: 500, body: Data("boom".utf8))
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [Self.requiredStandaloneCheck()],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, false, "the monitor keeps reporting its own failure")
        XCTAssertNil(ci?.payload)

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.headOID, "sha1")
        XCTAssertEqual(capture?.evaluationChecks.map(\.id), ["check-900"])
        XCTAssertNil(capture?.incompleteReason, "the capture read itself was complete")
        XCTAssertEqual(
            rollupQueries.map { $0.contains("isRequired") },
            [false, true],
            "one read per audience: the monitor's failing one and the capture's"
        )
    }

    /// An exhausted or rejected budget is the one monitor failure that also stops the
    /// capture read: spending more cannot succeed.
    func testMonitorRateLimitFailureDoesNotSpendMoreBudget() async {
        var rollupQueries = 0
        let limitedHeaders = [
            "X-RateLimit-Limit": "5000",
            "X-RateLimit-Remaining": "0",
            "X-RateLimit-Reset": "\(Int(Date().timeIntervalSince1970) + 60)"
        ]
        MonitorAcquisitionFixture.reset { request in
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                rollupQueries += 1
                return MonitorAcquisitionFixture.http(status: 429, body: Data(), headers: limitedHeaders)
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(rollupQueries, 1, "a rate-limited monitor read stops the CI work")
        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, false)
        XCTAssertNil(outcome.captures.first, "no capture is produced from a refused budget")
    }

    /// The monitor's own write finishes before the capture read starts, REST jobs included.
    func testCaptureReadRunsAfterTheMonitorFinishedItsOwnReads() async {
        var sequence: [String] = []
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                sequence.append("jobs")
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                sequence.append("runs")
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                sequence.append(MonitorAcquisitionFixture.queryText(request).contains("isRequired") ? "rollup-required" : "rollup-monitor")
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [Self.requiredStandaloneCheck()],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        _ = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(
            sequence,
            ["rollup-monitor", "runs", "jobs", "rollup-required"],
            "the monitor's rollup, runs and jobs all finish before the capture read is sent"
        )
    }

    /// The capture read stops when the page reports a GraphQL budget under the floor, even
    /// though a downgraded re-read and another page are still pending. What the page did
    /// confirm is kept.
    func testEvaluationStopsWhenThePageReportsAnExhaustedBudget() async {
        var rollupQueries: [String] = []
        let lowBudget = [
            "X-RateLimit-Limit": "5000",
            "X-RateLimit-Remaining": "5",
            "X-RateLimit-Reset": "\(Int(Date().timeIntervalSince1970) + 3600)"
        ]
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                let text = MonitorAcquisitionFixture.queryText(request)
                rollupQueries.append(text)
                if text.contains("isRequired") {
                    // Partial page plus a pending cursor, and almost no budget left.
                    let body = MonitorAcquisitionFixture.encode(["data": ["repository": ["pullRequest": [
                        "commits": ["nodes": [["commit": [
                            "oid": "sha1",
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [Self.requiredStandaloneCheck(), NSNull()],
                                "pageInfo": ["hasNextPage": true, "endCursor": "CUR1"]
                            ]]
                        ]]]]
                    ]]]])
                    return MonitorAcquisitionFixture.http(
                        status: 200,
                        body: body,
                        headers: lowBudget,
                        graphQLErrors: [[
                            "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                            "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit",
                                     "statusCheckRollup", "contexts", "nodes", 1, "isRequired"]
                        ]]
                    )
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse()
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(
            rollupQueries.map { $0.contains("isRequired") },
            [false, true],
            "neither the downgraded re-read nor the next page is sent on an exhausted budget"
        )

        let ci = outcome.observations.first?.observation(for: .ci)
        XCTAssertEqual(ci?.isComplete, true, "the monitor's own read is untouched")

        let capture = outcome.captures.first
        XCTAssertEqual(capture?.incompleteReason?.kind, .rateLimited)
        XCTAssertEqual(capture?.evaluationChecks.map(\.id), ["check-900"], "the confirmed entry survives")
        XCTAssertEqual(capture?.rollupState, "FAILURE", "the rollup state of the page is kept")
        XCTAssertEqual(capture?.headOID, "sha1")
    }

    /// The decision to fetch another rollup page, in every combination that matters. Pure, so
    /// the branches are enumerated instead of reached through an HTTP fixture.
    func testNextPageDecisionAfterADowngradedRead() {
        let floor = MonitorAcquisitionLimit.rateLimitFloor

        func decide(_ reported: Bool, _ remaining: Int?, _ stops: Bool = true) -> MonitorPageBudget.NextPage {
            MonitorPageBudget.nextPage(
                downgradeReportedRemaining: reported,
                remaining: remaining,
                floor: floor,
                stopsWhenBudgetLow: stops
            )
        }

        XCTAssertEqual(decide(true, floor + 1), .fetch, "budget reported and above the floor")
        XCTAssertEqual(decide(true, floor - 1), .budgetBelowFloor, "budget reported and below the floor")
        XCTAssertEqual(decide(true, nil), .fetch, "nothing reported this page, nothing stale to trust")
        XCTAssertEqual(
            decide(false, floor + 100), .budgetFigureLost,
            "the downgraded re-read said nothing, so the older figure cannot justify a page"
        )
        XCTAssertEqual(decide(false, nil), .budgetFigureLost)
        XCTAssertEqual(
            decide(false, floor - 1, false), .fetch,
            "the monitor's own read keeps its original paging behaviour"
        )
        XCTAssertEqual(decide(true, floor - 1, false), .fetch, "and ignores the floor as before")
    }

    /// A page that changed head *and* was rejected *and* arrived on an exhausted budget must
    /// not leave its partial data behind: the head check runs before the page is kept.
    func testBudgetStopDoesNotKeepAPageThatChangedHead() async {
        var rollupQueries: [String] = []
        let lowBudget = [
            "X-RateLimit-Limit": "5000",
            "X-RateLimit-Remaining": "5",
            "X-RateLimit-Reset": "\(Int(Date().timeIntervalSince1970) + 3600)"
        ]
        MonitorAcquisitionFixture.reset { request in
            let path = request.url?.path ?? ""
            if path.contains("/actions/runs"), path.contains("/jobs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.jobsBody())
            }
            if path.contains("/actions/runs") {
                return MonitorAcquisitionFixture.http(status: 200, body: Self.runsBody())
            }
            if MonitorAcquisitionFixture.queryName(request) == "MonitorStandaloneChecks" {
                let text = MonitorAcquisitionFixture.queryText(request)
                rollupQueries.append(text)
                if text.contains("isRequired") {
                    // A different commit, a rejected field, and no budget left to re-read.
                    let body = MonitorAcquisitionFixture.encode(["data": ["repository": ["pullRequest": [
                        "commits": ["nodes": [["commit": [
                            "oid": "sha9",
                            "statusCheckRollup": ["state": "FAILURE", "contexts": [
                                "nodes": [["__typename": "CheckRun", "id": "901", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                                "pageInfo": ["hasNextPage": false, "endCursor": nil]
                            ]]
                        ]]]]
                    ]]]])
                    return MonitorAcquisitionFixture.http(
                        status: 200,
                        body: body,
                        headers: lowBudget,
                        graphQLErrors: [[
                            "message": "Field 'isRequired' doesn't exist on type 'CheckRun'",
                            "path": ["repository", "pullRequest", "commits", "nodes", 0, "commit",
                                     "statusCheckRollup", "contexts", "nodes", 0, "isRequired"]
                        ]]
                    )
                }
                return MonitorAcquisitionFixture.repositoryPullRequest([
                    "commits": ["nodes": [["commit": [
                        "oid": "sha1",
                        "statusCheckRollup": ["state": "FAILURE", "contexts": [
                            "nodes": [["__typename": "CheckRun", "id": "900", "name": "lint", "status": "COMPLETED", "conclusion": "FAILURE"]],
                            "pageInfo": ["hasNextPage": false, "endCursor": nil]
                        ]]
                    ]]]]
                ])
            }
            return Self.headerResponse(head: "sha1")
        }

        let outcome = await makeClient().fetchMonitorObservations(
            for: [monitoredPR()],
            viewer: viewer,
            sources: [.ci]
        )

        XCTAssertEqual(
            rollupQueries.map { $0.contains("isRequired") },
            [false, true],
            "the page already answered below the floor, so no downgraded re-read is sent"
        )
        XCTAssertNil(outcome.captures.first, "a page from another commit is never kept")
    }

    // MARK: - Fixture builders

    private static func headerResponse(head: String = "sha1") -> (HTTPURLResponse, Data) {
        MonitorAcquisitionFixture.aliasedPullRequest([
            "id": "PR_NODE_1",
            "state": "OPEN",
            "isDraft": false,
            "title": "Add feature",
            "url": "https://github.com/owner/repo/pull/7",
            "baseRefName": "main",
            "headRefName": "feature",
            "updatedAt": "2023-11-14T22:13:20Z",
            "repository": ["isArchived": false],
            "commits": commits(head)
        ])
    }

    private static func review(id: String, state: String) -> [String: Any] {
        [
            "id": id,
            "author": ["login": "alice"],
            "state": state,
            "body": "",
            "url": "https://github.com/owner/repo/pull/7#pullrequestreview-\(id)",
            "submittedAt": "2023-11-14T22:13:20Z",
            "commit": ["oid": "sha1"]
        ]
    }

    private static func threadComment(id: String) -> [String: Any] {
        [
            "id": id,
            "author": ["login": "alice"],
            "body": "note",
            "url": "https://github.com/owner/repo/pull/7#discussion_r\(id)",
            "createdAt": "2023-11-14T22:13:20Z",
            "path": "a.swift",
            "line": 3,
            "pullRequestReview": ["id": "R1", "state": "COMMENTED"]
        ]
    }

    private static func issueComment(id: String) -> [String: Any] {
        [
            "id": id,
            "author": ["login": "alice"],
            "body": "hello",
            "url": "https://github.com/owner/repo/pull/7#issuecomment-\(id)",
            "createdAt": "2023-11-14T22:13:20Z",
        ]
    }

    private static func commits(_ oid: String) -> [String: Any] {
        ["nodes": [["commit": ["oid": oid]]]]
    }

    private static func searchNode(id: String, number: Int) -> [String: Any] {
        [
            "id": id,
            "number": number,
            "title": "PR \(number)",
            "url": "https://github.com/owner/repo/pull/\(number)",
            "state": "OPEN",
            "isDraft": false,
            "headRefOid": "sha1",
            "updatedAt": "2023-11-14T22:13:20Z",
            "repository": ["owner": ["login": "owner"], "name": "repo"],
            "commits": commits("sha1")
        ]
    }

    private static func searchResponse(nodes: [[String: Any]], hasNextPage: Bool, endCursor: String?) -> (HTTPURLResponse, Data) {
        var pageInfo: [String: Any] = ["hasNextPage": hasNextPage]
        if let endCursor {
            pageInfo["endCursor"] = endCursor
        }
        let body: [String: Any] = [
            "data": [
                "search": [
                    "issueCount": nodes.count,
                    "pageInfo": pageInfo,
                    "nodes": nodes
                ]
            ]
        ]
        return MonitorAcquisitionFixture.json(body)
    }

    private static func runsBody() -> Data {
        MonitorAcquisitionFixture.encode([
            "total_count": 1,
            "workflow_runs": [[
                "id": 555,
                "name": "CI",
                "run_attempt": 2,
                "status": "completed",
                "conclusion": "failure",
                "html_url": "https://github.com/owner/repo/actions/runs/555",
                "head_sha": "sha1"
            ]]
        ])
    }

    private static func jobsBody() -> Data {
        MonitorAcquisitionFixture.encode([
            "total_count": 1,
            "jobs": [[
                "id": 777,
                "name": "build",
                "status": "completed",
                "conclusion": "failure",
                "html_url": "https://github.com/owner/repo/actions/runs/555/job/777",
                "started_at": "2023-11-14T22:00:00Z",
                "completed_at": "2023-11-14T22:10:00Z"
            ]]
        ])
    }

    private static func requiredStandaloneCheck() -> [String: Any] {
        [
            "__typename": "CheckRun",
            "id": "900",
            "databaseId": 900,
            "name": "lint",
            "conclusion": "FAILURE",
            "status": "COMPLETED",
            "detailsUrl": "https://example.com/lint",
            "isRequired": true
        ]
    }

    private static func optionalWorkflowBackedCheck() -> [String: Any] {
        [
            "__typename": "CheckRun",
            "id": "901",
            "databaseId": 901,
            "name": "build",
            "conclusion": "FAILURE",
            "status": "COMPLETED",
            "detailsUrl": "https://example.com/build",
            "isRequired": false,
            "checkSuite": ["workflowRun": ["databaseId": 555, "runAttempt": 2]]
        ]
    }

    private static func requiredStatusContext() -> [String: Any] {
        [
            "__typename": "StatusContext",
            "id": "SC1",
            "context": "ci/legacy",
            "state": "FAILURE",
            "targetUrl": "https://example.com/legacy",
            "isRequired": true
        ]
    }

    private static func standaloneCheck() -> [String: Any] {
        [
            "__typename": "CheckRun",
            "id": "900",
            "name": "lint",
            "conclusion": "FAILURE",
            "status": "COMPLETED",
            "detailsUrl": "https://example.com/lint"
        ]
    }

    private static func workflowBackedCheck() -> [String: Any] {
        [
            "__typename": "CheckRun",
            "id": "901",
            "name": "build",
            "conclusion": "FAILURE",
            "status": "COMPLETED",
            "detailsUrl": "https://example.com/build",
            "checkSuite": ["workflowRun": ["databaseId": 555, "runAttempt": 2]]
        ]
    }
}

private final class MonitorAcquisitionFixture: URLProtocol {
    typealias Handler = (URLRequest) -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handler: Handler?

    static func reset(handler: Handler? = nil) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    static func queryText(_ request: URLRequest) -> String {
        guard let body = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return ""
        }
        return object["query"] as? String ?? ""
    }

    static func queryName(_ request: URLRequest) -> String {
        let text = queryText(request)
        guard let range = text.range(of: "query ") else { return "" }
        let rest = text[range.upperBound...]
        return String(rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
    }

    static func variables(_ request: URLRequest) -> [String: Any] {
        guard let body = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return [:]
        }
        return object["variables"] as? [String: Any] ?? [:]
    }

    /// Body for a query that aliases `repository`: the code reads `data.pr_0` and wraps
    /// that value under `repository` itself, so the alias value is the pull request.
    static func aliasedPullRequest(_ pullRequest: [String: Any], alias: String = "pr_0") -> (HTTPURLResponse, Data) {
        json(["data": [alias: ["pullRequest": pullRequest]]])
    }

    /// Body for a query whose selection is a literal `repository` field. `errors` models a
    /// field-level rejection that still returns partial `data`.
    static func repositoryPullRequest(
        _ pullRequest: [String: Any],
        errors: [[String: Any]] = []
    ) -> (HTTPURLResponse, Data) {
        var body: [String: Any] = ["data": ["repository": ["pullRequest": pullRequest]]]
        if !errors.isEmpty { body["errors"] = errors }
        return json(body)
    }

    /// Body for a `node(id:)` alias: the alias value is the node object, unwrapped.
    static func nodeAlias(_ node: [String: Any], alias: String = "t_0") -> (HTTPURLResponse, Data) {
        json(["data": [alias: node]])
    }

    static func json(_ body: [String: Any]) -> (HTTPURLResponse, Data) {
        http(status: 200, body: encode(body))
    }

    static func http(
        status: Int,
        body: Data,
        headers: [String: String] = [:],
        graphQLErrors: [[String: Any]] = []
    ) -> (HTTPURLResponse, Data) {
        var fields = ["Content-Type": "application/json"]
        fields.merge(headers) { _, new in new }
        let response = HTTPURLResponse(
            url: URL(string: "https://api.github.com/graphql")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: fields
        )!
        guard !graphQLErrors.isEmpty else { return (response, body) }
        // A field-level rejection still carries usable `data`, so merge the errors into the
        // body instead of replacing it.
        guard var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return (response, body)
        }
        object["errors"] = graphQLErrors
        return (response, encode(object))
    }

    static func encode(_ body: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = Self.materializedRequest(from: request)
        Self.lock.lock()
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func materializedRequest(from request: URLRequest) -> URLRequest {
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        let capacity = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        var body = Data()
        while true {
            let count = stream.read(buffer, maxLength: capacity)
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        var materialized = request
        materialized.httpBodyStream = nil
        materialized.httpBody = body
        return materialized
    }
}

// MARK: - Ready-for-review grading

/// The Ready answer is one request whose reply decides one SLA, and its four possible replies must
/// not collapse into two. These cells drive the grading directly: it takes plain values, so no
/// network is involved, and the acquisition path only has to prove it feeds those values.
final class MonitorReadyCaptureGradingTests: XCTestCase {
    private func grade(
        aliasFailed: Bool = false,
        answeredHead: String? = "sha1",
        expectedHead: String? = "sha1",
        createdAt: Date? = nil,
        eventDates: [Date?]? = [],
        hasPageInfo: Bool = true
    ) -> MonitorReadyForReviewCapture {
        GitHubAPIClient.monitorReadyCapture(
            aliasFailed: aliasFailed,
            answeredHead: answeredHead,
            expectedHead: expectedHead,
            createdAt: createdAt,
            eventDates: eventDates,
            hasPageInfo: hasPageInfo
        )
    }

    /// Same head, one dated event: a complete answer carrying that time.
    func testAnEventOnThisHeadIsACompleteAnswerWithItsTime() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let capture = grade(eventDates: [at])
        XCTAssertEqual(capture.isComplete, true)
        XCTAssertEqual(capture.readyForReviewAt, at)
        XCTAssertNil(capture.reason)
    }

    /// Same head, no events: complete, and the absence is the answer.
    func testNoEventsOnThisHeadIsACompleteAnswerWithoutATime() {
        let capture = grade(eventDates: [])
        XCTAssertEqual(capture.isComplete, true)
        XCTAssertNil(capture.readyForReviewAt, "there is no time, and that is the finding")
        XCTAssertNil(capture.reason)
    }

    /// An event this response could not date is **not** "no events": there was one, and its time is
    /// unknown. Collapsing the two would let the engine date the wait from the PR's creation.
    func testAnEventWithoutATimeIsUnavailableRatherThanEmpty() {
        let capture = grade(eventDates: [nil])
        XCTAssertEqual(capture.isComplete, false, "an undated event is not an empty timeline")
        XCTAssertNil(capture.readyForReviewAt)
        XCTAssertNotNil(capture.reason)
    }

    /// A failed alias, another head, a missing `pageInfo` and a continuing page are all "asked and
    /// not answered" — never a complete empty answer.
    func testAnythingThatIsNotAnAnswerIsIncomplete() {
        let cells: [(String, MonitorReadyForReviewCapture)] = [
            ("alias failed", grade(aliasFailed: true)),
            ("other head", grade(answeredHead: "sha2")),
            ("no answered head", grade(answeredHead: nil)),
            ("no expected head", grade(expectedHead: nil)),
            ("two empty heads", grade(answeredHead: "", expectedHead: "")),
            ("no pageInfo", grade(hasPageInfo: false)),
            ("no timeline", grade(eventDates: nil)),
            ("empty answered head", grade(answeredHead: "")),
        ]
        for (label, capture) in cells {
            XCTAssertEqual(capture.isComplete, false, label)
            XCTAssertNil(capture.readyForReviewAt, label)
            XCTAssertNotNil(capture.reason, label)
        }
    }
}

@MainActor
final class MonitorAccountTransitionTests: XCTestCase {
    private var directory: URL!
    private var session: URLSession!
    private var savedConfiguration: Any?

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghpr-account-transitions-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MonitorAcquisitionFixture.self]
        session = URLSession(configuration: configuration)
        savedConfiguration = UserDefaults.standard.object(forKey: "PRDashboard.Configuration")
        UserDefaults.standard.removeObject(forKey: "PRDashboard.Configuration")
    }

    override func tearDown() {
        if let savedConfiguration {
            UserDefaults.standard.set(savedConfiguration, forKey: "PRDashboard.Configuration")
        } else {
            UserDefaults.standard.removeObject(forKey: "PRDashboard.Configuration")
        }
        MonitorAcquisitionFixture.reset()
        try? FileManager.default.removeItem(at: directory)
        session = nil
        super.tearDown()
    }

    private func makeOAuth(_ box: AuthBox) -> GitHubOAuthManager {
        GitHubOAuthManager(
            loadSavedAuth: false,
            loadPersistedAuthState: { box.state },
            invalidatePersistedAuthCache: {},
            deletePersistedAuthState: {}
        )
    }

    private func makeMonitor(_ configuration: Configuration) -> PRActivityMonitor {
        PRActivityMonitor(
            store: PRActivityStore(directoryURL: directory),
            configuration: configuration
        )
    }

    private func makeManager(
        _ configuration: Configuration,
        monitor: PRActivityMonitor,
        oauth: GitHubOAuthManager
    ) -> PRManager {
        let manager = PRManager(
            apiClient: GitHubAPIClient(token: "fixture-token", session: session),
            notificationManager: NotificationManager(useSystemNotificationCenter: false),
            oauthManager: oauth,
            loadKeychainSecrets: false,
            activityMonitor: monitor
        )
        manager.updateConfiguration(configuration)
        return manager
    }

    private func waitUntil(
        _ timeout: TimeInterval = 5,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    func testChangingTheEndpointDropsTheOldAccountAndBindsTheNextOne() async {
        let viewer = MonitorViewerIdentity(nodeID: "U_ONE", login: "one", databaseID: 1)
        let stub = StubMonitorAcquisition(viewer: viewer)
        var configuration = Configuration.default
        configuration.monitorEnabled = true
        let monitor = makeMonitor(configuration)
        let box = AuthBox(AuthState(accessToken: "token-a", username: "one", authMethod: .pat))
        let oauth = makeOAuth(box)
        let manager = makeManager(configuration, monitor: monitor, oauth: oauth)
        monitor.setAcquisition(stub)
        oauth.loadSavedAuth()

        let firstAccount = MonitorAccountKey(endpoint: "", viewerNodeID: "U_ONE", login: "one")
        let boundFirst = await waitUntil {
            manager.notificationRecorder.account?.isSameAccount(as: firstAccount) == true
        }
        XCTAssertTrue(boundFirst, "the first pass binds the account it actually queried")

        var moved = configuration
        moved.graphQLEndpoint = "https://ghe.example.com/graphql"
        manager.updateConfiguration(moved)

        XCTAssertNil(manager.notificationRecorder.account, "the old server's ledger goes immediately")
        XCTAssertNil(manager.activityMonitor.snapshot.account, "and the viewer cached for it")
        XCTAssertFalse(manager.activityMonitor.snapshot.isRunning, "the monitor was stopped by the switch")

        let secondAccount = MonitorAccountKey(
            endpoint: "https://ghe.example.com/graphql",
            viewerNodeID: "U_ONE",
            login: "one"
        )
        let boundSecond = await waitUntil {
            manager.notificationRecorder.account?.isSameAccount(as: secondAccount) == true
        }
        XCTAssertTrue(boundSecond, "the restarted monitor binds what the new endpoint reports")
        XCTAssertTrue(manager.activityMonitor.snapshot.isRunning, "the monitor was started again, not just unbound")
    }

    func testSwitchingCredentialsDropsTheOldIdentityBeforeBindingTheNext() async {
        let reads = ViewerReadLog()
        MonitorAcquisitionFixture.reset { request in
            guard MonitorAcquisitionFixture.queryName(request) == "MonitorViewerIdentity" else {
                return MonitorAcquisitionFixture.http(status: 400, body: Data())
            }
            let token = (request.value(forHTTPHeaderField: "Authorization") ?? "")
                .replacingOccurrences(of: "Bearer ", with: "")
            reads.note(token)
            let nodeID = token == "token-b" ? "U_B" : "U_A"
            let login = token == "token-b" ? "bob" : "alice"
            return MonitorAcquisitionFixture.json([
                "data": ["viewer": ["id": nodeID, "login": login, "databaseId": 1]]
            ])
        }

        var configuration = Configuration.default
        configuration.monitorEnabled = true
        let monitor = makeMonitor(configuration)
        let box = AuthBox(AuthState(accessToken: "token-a", username: "alice", authMethod: .pat))
        let oauth = makeOAuth(box)
        let manager = makeManager(configuration, monitor: monitor, oauth: oauth)
        oauth.loadSavedAuth()

        let accountA = MonitorAccountKey(endpoint: "", viewerNodeID: "U_A", login: "alice")
        let boundA = await waitUntil { manager.notificationRecorder.account?.isSameAccount(as: accountA) == true }
        XCTAssertTrue(boundA, "the ledger follows the identity A's token reports")

        box.state = AuthState(accessToken: "token-b", username: "bob", authMethod: .pat)
        oauth.loadSavedAuth()

        XCTAssertNil(manager.notificationRecorder.account, "A's ledger is dropped the moment the credential changes")
        XCTAssertNil(manager.activityMonitor.snapshot.account, "so is the cached viewer that named A")

        let accountB = MonitorAccountKey(endpoint: "", viewerNodeID: "U_B", login: "bob")
        let boundB = await waitUntil { manager.notificationRecorder.account?.isSameAccount(as: accountB) == true }
        XCTAssertTrue(boundB, "the next pass binds whatever identity B's token reports")
        XCTAssertFalse(
            manager.notificationRecorder.account?.isSameAccount(as: accountA) ?? true,
            "and it is not A's identity under a new login"
        )
        XCTAssertTrue(reads.values.contains("token-b"), "B was really queried; the rebind is not a leftover")
    }

    func testRepublishingTheSameCredentialKeepsTheBindingAndTheCachedViewer() async {
        let reads = ViewerReadLog()
        MonitorAcquisitionFixture.reset { request in
            guard MonitorAcquisitionFixture.queryName(request) == "MonitorViewerIdentity" else {
                return MonitorAcquisitionFixture.http(status: 400, body: Data())
            }
            reads.note((request.value(forHTTPHeaderField: "Authorization") ?? ""))
            return MonitorAcquisitionFixture.json([
                "data": ["viewer": ["id": "U_A", "login": "alice", "databaseId": 1]]
            ])
        }

        var configuration = Configuration.default
        configuration.monitorEnabled = true
        let monitor = makeMonitor(configuration)
        let state = AuthState(accessToken: "token-a", username: "alice", authMethod: .pat)
        let box = AuthBox(state)
        let oauth = makeOAuth(box)
        let manager = makeManager(configuration, monitor: monitor, oauth: oauth)
        oauth.loadSavedAuth()

        let accountA = MonitorAccountKey(endpoint: "", viewerNodeID: "U_A", login: "alice")
        let boundA = await waitUntil { manager.notificationRecorder.account?.isSameAccount(as: accountA) == true }
        XCTAssertTrue(boundA)
        let readsAfterBinding = reads.count

        box.state = state
        oauth.loadSavedAuth()
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertTrue(
            manager.notificationRecorder.account?.isSameAccount(as: accountA) == true,
            "the same credential published twice is the same account, not a switch"
        )
        XCTAssertTrue(manager.activityMonitor.snapshot.account?.isSameAccount(as: accountA) == true)
        XCTAssertTrue(manager.activityMonitor.snapshot.isRunning, "nothing was signed out")
        XCTAssertEqual(reads.count, readsAfterBinding, "the cached viewer survived; a drop would read it again")
    }
}

final class PRManagerMuteAccountKeyTests: XCTestCase {
    private let upper = MonitorAccountKey(endpoint: "https://host/x/aaG", viewerNodeID: "U_1", login: "one")
    private let lower = MonitorAccountKey(endpoint: "https://host/x/aaa", viewerNodeID: "U_1", login: "one")

    func testTwoSameHostEndpointsThatDifferOnlyInCaseKeepSeparateStoreKeys() {
        let upperKey = UserDefaultsPRMuteStore.key(for: upper)
        let lowerKey = UserDefaultsPRMuteStore.key(for: lower)

        XCTAssertNotEqual(upperKey, lowerKey, "a GraphQL path is case-sensitive")
        XCTAssertNotEqual(
            upperKey.lowercased(),
            lowerKey.lowercased(),
            "two paths that differ only in case must not fold together once the key is lowercased"
        )
        XCTAssertEqual(upperKey, UserDefaultsPRMuteStore.key(for: upper), "and deterministic")
        XCTAssertTrue(
            upperKey.hasSuffix(upper.identityDigest),
            "the activity history, the ledger and the mute records have to key the same account the same way"
        )
    }

    func testMuteRecordsWrittenUnderOneEndpointAreNotVisibleUnderAnother() {
        let suite = "ghpr-mute-key-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPRMuteStore(defaults: defaults)

        let deadline = Date().addingTimeInterval(3600)
        store.set(PRMuteRecord(horizon: .untilMerged), account: upper, identity: "owner/repo#1")
        store.set(PRMuteRecord(horizon: .until, until: deadline), account: lower, identity: "owner/repo#1")

        XCTAssertEqual(
            PRMuteResolver(store: store, account: upper).state(for: "owner/repo#1"),
            .untilMerged
        )
        // The store hands a date back through a plist, so it is compared at the precision it survives.
        guard case .until(let readBack) = PRMuteResolver(store: store, account: lower).state(for: "owner/repo#1")
        else { return XCTFail("the other path's record must still be its own timed mute, not the first one") }
        XCTAssertEqual(readBack.timeIntervalSince1970, deadline.timeIntervalSince1970, accuracy: 0.001,
                       "neither write may overwrite the other; each path keeps its own horizon")
    }
}

private final class AuthBox {
    var state: AuthState
    init(_ state: AuthState) { self.state = state }
}

private final class ViewerReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func note(_ token: String) {
        lock.lock()
        entries.append(token)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }
}

private final class StubMonitorAcquisition: MonitorAcquisitionProviding {
    private let viewer: MonitorViewerIdentity

    init(viewer: MonitorViewerIdentity) {
        self.viewer = viewer
    }

    var rateLimitHeadroom: RateLimitInfo { .empty }

    func fetchViewerIdentity() async throws -> MonitorViewerIdentity { viewer }

    func fetchMonitorDiscovery(scope: MonitorDiscoveryScope) async throws -> MonitorDiscoveryOutcome {
        MonitorDiscoveryOutcome(
            discovered: [],
            coverage: MonitorDiscoveryCoverage(
                queries: MonitorOrigin.allCases.map {
                    MonitorDiscoveryCoverage.QueryResult(
                        origin: $0,
                        isComplete: true,
                        incompleteReason: nil,
                        referenceCount: 0
                    )
                },
                attemptedAt: Date()
            )
        )
    }

    func fetchMonitorObservations(
        for prs: [MonitoredPR],
        viewer: MonitorViewerIdentity,
        sources: Set<MonitorSourceKind>
    ) async -> MonitorSnapshotOutcome {
        .empty
    }
}
