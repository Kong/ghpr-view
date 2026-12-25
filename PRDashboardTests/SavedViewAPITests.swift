import XCTest
@testable import PRDashboard

/// Contract tests for the Saved Views socket surface. They assert the two promises the whole
/// "schemaVersion stays 2, additive only" decision rests on: unknown enum values still decode
/// (because the wire carries strings), and the four older commands encode exactly as before.
final class SavedViewAPITests: XCTestCase {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LocalAPIJSON.decode(type, from: Data(json.utf8))
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try LocalAPIJSON.encode(value), as: UTF8.self)
    }

    // MARK: - Tolerant decoding

    func testAnUnknownStageDecodesInsteadOfFailingTheWholeResponse() throws {
        // A future app build adds a stage. The installed CLI must still read the response.
        let query = try decode(SavedViewAPIViewQuery.self, """
        {"view":null,"generatedAt":"2026-12-09T00:00:00Z","items":[{"repository":"SampleOrg/sampleorg","number":1,"title":"t",
        "authorLogin":null,"url":"https://github.com/SampleOrg/sampleorg/pull/1",
        "stage":"future_stage","primaryActor":"future_actor","blockers":[],
        "updatedAt":"2026-12-09T00:00:00Z"}],
        "viewTotalCount":1,"matchedCount":1,"truncated":false,"incompleteSources":[]}
        """)
        XCTAssertEqual(query.items.first?.stage, "future_stage")
        XCTAssertEqual(query.items.first?.primaryActor, "future_actor")
    }

    func testAnUnknownBlockerKindDecodes() throws {
        let item = try decode(SavedViewAPIItem.self, """
        {"repository":"SampleOrg/sampleorg","number":1,"title":"t","authorLogin":"alice",
        "url":"https://github.com/SampleOrg/sampleorg/pull/1","stage":"blocked","primaryActor":"author",
        "blockers":[{"kind":"brand_new_reason","isBlocking":true,"severity":95,"count":2,
        "since":"2026-12-08T00:00:00Z"}],
        "updatedAt":"2026-12-09T00:00:00Z"}
        """)
        XCTAssertEqual(item.blockers.first?.kind, "brand_new_reason")
        XCTAssertEqual(item.blockers.first?.severity, 95)
    }

    // MARK: - Wire shapes

    func testStageCountsEncodeAsAJSONObject() throws {
        let counts = SavedViewAPIRequests.stageCounts(for: [
            item(stage: .blocked), item(stage: .blocked), item(stage: .ready)
        ])
        let json = try encodeJSON(counts)
        XCTAssertEqual(json, #"{"blocked":2,"ready":1}"#)
    }

    func testNilFieldsAreOmittedSoOlderCommandsStayByteIdentical() throws {
        let response = LocalAPIResponse.success()
        XCTAssertEqual(try encodeJSON(response), #"{"ok":true,"schemaVersion":2}"#)
    }

    func testTheFourOlderCommandsEncodeExactlyAsBefore() throws {
        let request = LocalAPIRequest(command: "pr", repository: "SampleOrg/sampleorg", number: 7)
        XCTAssertEqual(
            try encodeJSON(request),
            #"{"command":"pr","number":7,"repository":"SampleOrg\/sampleorg"}"#
        )
        let ping = LocalAPIRequest(command: "import_review", repository: "SampleOrg/sampleorg", number: 7)
        XCTAssertEqual(
            try encodeJSON(ping),
            #"{"command":"import_review","number":7,"repository":"SampleOrg\/sampleorg"}"#
        )
    }

    func testARequestRoundTripsThroughJSON() throws {
        let request = LocalAPIRequest(
            command: .viewQuery,
            viewID: "release-3-10",
            filters: ["ci_failed", "blocked"],
            detailLevel: "full",
            limit: 7,
            refresh: true
        )
        XCTAssertEqual(try decode(LocalAPIRequest.self, try encodeJSON(request)), request)
    }

    func testASuccessResponseCarriesExactlyOnePayload() {
        let response = LocalAPIResponse.success(
            viewQuery: SavedViewAPIViewQuery(
                view: nil, generatedAt: Date(timeIntervalSince1970: 0), items: [],
                viewTotalCount: 0, matchedCount: 0, truncated: false, incompleteSources: []
            )
        )
        XCTAssertEqual(response.nonNilPayloadCount, 1)
        XCTAssertNil(response.error)
    }

    func testAFailureResponseCarriesNoPayload() {
        let response = LocalAPIResponse.failure(
            code: .notFound,
            message: "No view",
            details: LocalAPIErrorDetails(
                viewID: "nope", repository: nil, milestone: nil, cachedAt: nil, stale: nil
            )
        )
        XCTAssertEqual(response.nonNilPayloadCount, 0)
        XCTAssertEqual(response.error?.details?.viewID, "nope")
        XCTAssertEqual(response.error?.code, "not_found")
    }

    func testAnOlderPRResponseFixtureStillDecodesAndReencodesIdentically() throws {
        // Bytes an installed CLI would already have on disk, with no Saved Views keys at all.
        let fixture = #"{"ok":true,"pullRequest":{"approvalCount":1,"author":"alice","changesRequestedCount":0,"checkFailureCount":0,"checkPendingCount":0,"checkSuccessCount":3,"ciIsRunning":false,"ciStatus":"success","ciWorkflows":[],"hasBaseConflicts":false,"id":7,"isDraft":false,"isPinned":true,"number":7,"repository":"SampleOrg\/sampleorg","section":"authored","state":"open","title":"Fix","unresolvedCount":0,"updatedAt":"2026-12-09T00:00:00Z","url":"https:\/\/github.com\/SampleOrg\/sampleorg\/pull\/7"},"schemaVersion":2}"#
        let response = try decode(LocalAPIResponse.self, fixture)
        XCTAssertEqual(response.pullRequest?.number, 7)
        XCTAssertEqual(try encodeJSON(response), fixture)
        XCTAssertEqual(response.nonNilPayloadCount, 1)
    }

    func testAnOlderReviewImportResponseFixtureStillDecodesAndReencodesIdentically() throws {
        let fixture = #"{"ok":true,"reviewImport":{"alreadyImported":false,"findingCount":2,"headSHA":"abc","importedAt":"2026-12-09T00:00:00Z","number":7,"repository":"SampleOrg\/sampleorg","runID":"r1"},"schemaVersion":2}"#
        let response = try decode(LocalAPIResponse.self, fixture)
        XCTAssertEqual(response.reviewImport?.findingCount, 2)
        XCTAssertEqual(try encodeJSON(response), fixture)
    }

    func testAnOlderSnapshotResponseGainsNoNewKeys() throws {
        let snapshot = LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: Date(timeIntervalSince1970: 0),
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "alice", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: Date(timeIntervalSince1970: 0), error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: Date(timeIntervalSince1970: 0), isLow: false),
            summary: LocalSummarySnapshot(
                authored: 0, reviewRequests: 0, mentioned: 0, directMentions: 0,
                mergedLast24h: 0, totalUnresolved: 0, authoredUnresolved: 0, readyToMerge: 0,
                changesRequested: 0, ciFailing: 0, ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: [], reviewRequests: [], mentioned: [], directMentions: [], mergedLast24h: []
            )
        )
        let json = try encodeJSON(LocalAPIResponse.success(snapshot: snapshot))
        for key in ["views", "viewQuery", "milestone", "search"] {
            XCTAssertFalse(json.contains("\"\(key)\""), "snapshot response must not gain \(key)")
        }
    }

    func testTheWholeSnapshotResponseThroughTheHandlerMatchesItsBaselineByteForByte() throws {
        // A pinned baseline, generated once from the current encoder: it cannot prove the shape is
        // right, but it catches any later drift, which a "these four keys are absent" check cannot.
        // Regenerating it requires a deliberate edit, which is the point.
        let snapshot = LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "alice", method: "oauth"),
            refresh: LocalRefreshSnapshot(
                status: "idle", isLoading: false,
                lastUpdated: Date(timeIntervalSince1970: 1_800_000_000), error: "boom"
            ),
            rateLimit: LocalRateLimitSnapshot(
                limit: 5000, remaining: 12, resetAt: Date(timeIntervalSince1970: 1_800_000_600), isLow: true
            ),
            summary: LocalSummarySnapshot(
                authored: 3, reviewRequests: 2, mentioned: 1, directMentions: 1,
                mergedLast24h: 4, totalUnresolved: 5, authoredUnresolved: 2, readyToMerge: 1,
                changesRequested: 1, ciFailing: 2, ciRunning: 1, waitingForMyReview: 3
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: [prSection(number: 1)], reviewRequests: [prSection(number: 2)],
                mentioned: [prSection(number: 3)], directMentions: [], mergedLast24h: [prSection(number: 4)]
            )
        )
        let response = LocalAPIHandler.response(
            for: LocalAPIRequest(command: .snapshot),
            snapshotProvider: { snapshot }
        )
        XCTAssertEqual(try encodeJSON(response), Self.snapshotBaseline)
    }

    func testTheFourNewCommandRequestsRoundTrip() throws {
        let requests: [LocalAPIRequest] = [
            LocalAPIRequest(command: .viewsList, viewKind: "milestone"),
            LocalAPIRequest(command: .viewQuery, viewID: "v", filters: ["ci_failed"], detailLevel: "full", limit: 5, refresh: true),
            LocalAPIRequest(command: .milestoneSummary, repository: "SampleOrg/sampleorg", milestone: "3.10.0", includeMerged: true),
            LocalAPIRequest(command: .prsSearch, query: "is:open", scope: "live_github", limit: 10)
        ]
        for request in requests {
            XCTAssertEqual(try decode(LocalAPIRequest.self, try encodeJSON(request)), request)
        }
    }

    func testMilestoneCountsRoundTripWithUnknowns() throws {
        let payload = SavedViewAPIMilestone(
            generatedAt: Date(timeIntervalSince1970: 0),
            repository: "SampleOrg/sampleorg",
            title: "3.10.0",
            dueOn: nil,
            mergedCount: 4,
            openCount: nil,
            closedUnmergedCount: nil,
            stageCounts: ["ready": 1],
            risks: [],
            blockingPrs: [],
            incompleteSources: ["ci"]
        )
        let decoded = try decode(SavedViewAPIMilestone.self, try encodeJSON(payload))
        XCTAssertEqual(decoded.mergedCount, 4)
        XCTAssertNil(decoded.openCount, "an unread count stays unknown, it does not become zero")
        XCTAssertNil(decoded.closedUnmergedCount)
    }

    // MARK: - Limits

    func testLimitsAreClampedPerSurface() {
        XCTAssertEqual(SavedViewAPISurface.socket.clamp(limit: nil), 50)
        XCTAssertEqual(SavedViewAPISurface.socket.clamp(limit: 0), 1)
        XCTAssertEqual(SavedViewAPISurface.socket.clamp(limit: 10_000), 200)
        XCTAssertEqual(SavedViewAPISurface.mcp.clamp(limit: nil), 20)
        XCTAssertEqual(SavedViewAPISurface.mcp.clamp(limit: 10_000), 50)
    }

    // MARK: - Request validation

    func testAnUnknownFilterValueIsRejectedInsteadOfMatchingNothing() {
        // The wire carries the tokens; the app rejects the one it does not know.
        let request = LocalAPIRequest(command: .viewQuery, viewID: "v", filters: ["ci_failed", "not_a_thing"])
        guard case .success(let query) = SavedViewAPIRequests.query(from: request, surface: .socket) else {
            return XCTFail("the wire layer must not reject filters itself")
        }
        guard case .failure(.invalidFilter(let value)) = SavedViewFilters.parseResult(query.filters) else {
            return XCTFail("expected invalid_filter")
        }
        XCTAssertEqual(value, "not_a_thing")
    }

    func testEveryKnownStageAndBlockerKindCanBeUsedAsAFilter() throws {
        // The CLI and MCP send raw strings and the app is the only judge, so a new stage or
        // blocker kind that cannot be filtered by would otherwise go unnoticed.
        for stage in PRStage.allCases {
            let parsed = try SavedViewFilters.parse([stage.rawValue])
            XCTAssertEqual(parsed.stages, [stage], stage.rawValue)
        }
        for kind in BlockerKind.allCases {
            let parsed = try SavedViewFilters.parse([kind.rawValue])
            XCTAssertEqual(parsed.blockers, [kind], kind.rawValue)
        }
    }

    func testFiltersAcceptBothBlockersAndStages() throws {
        let filters = try SavedViewFilters.parse(["ci_failed,merge_conflict", "blocked"])
        XCTAssertEqual(filters.blockers, [.ciFailed, .mergeConflict])
        XCTAssertEqual(filters.stages, [.blocked])
        XCTAssertTrue(filters.matches(stage: .blocked, blockers: [.ciFailed]))
        XCTAssertFalse(filters.matches(stage: .ready, blockers: [.ciFailed]))
        XCTAssertFalse(filters.matches(stage: .blocked, blockers: [.stale]))
    }

    func testAQueryWithoutASubjectIsAnInvalidRequest() {
        let result = SavedViewAPIRequests.query(from: LocalAPIRequest(command: .viewQuery), surface: .socket)
        guard case .failure(.invalidRequest) = result else {
            return XCTFail("expected invalid_request, got \(result)")
        }
    }

    func testAViewQueryWithBothSubjectsIsAnInvalidRequest() {
        let both = LocalAPIRequest(
            command: .viewQuery, viewID: "v", query: "is:open"
        )
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.query(from: both, surface: .socket) else {
            return XCTFail("expected invalid_request when both viewID and query are given")
        }
    }

    func testASearchRequiresAQueryAndRejectsAViewID() {
        let missing = LocalAPIRequest(command: .prsSearch)
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.query(from: missing, surface: .socket, mode: .search) else {
            return XCTFail("prs_search without a query must fail")
        }
        let withView = LocalAPIRequest(command: .prsSearch, viewID: "v", query: "is:open")
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.query(from: withView, surface: .socket, mode: .search) else {
            return XCTFail("prs_search with a viewID must fail")
        }
        let ok = LocalAPIRequest(command: .prsSearch, query: "is:open")
        guard case .success = SavedViewAPIRequests.query(from: ok, surface: .socket, mode: .search) else {
            return XCTFail("expected success")
        }
    }

    func testAnUnknownDetailLevelOrScopeIsRejected() {
        let badDetail = LocalAPIRequest(command: .viewQuery, viewID: "v", detailLevel: "verbose")
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.query(from: badDetail, surface: .socket) else {
            return XCTFail("expected invalid_request")
        }
        let badScope = LocalAPIRequest(command: .prsSearch, query: "is:open", scope: "internet")
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.query(from: badScope, surface: .socket, mode: .search) else {
            return XCTFail("expected invalid_request")
        }
    }

    func testAValidQueryCarriesTheClampedSurfaceLimit() {
        let request = LocalAPIRequest(
            command: .viewQuery, viewID: "v", filters: ["ci_failed"], limit: 5000
        )
        guard case .success(let query) = SavedViewAPIRequests.query(from: request, surface: .mcp) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(query.limit, 50)
        // Filters stay raw at this layer; the app parses them where the models live.
        XCTAssertEqual(query.filters, ["ci_failed"])
        XCTAssertEqual(query.detailLevel, .compact, "compact is the default")
        XCTAssertFalse(query.includeLocalNote, "local notes are opt-in and not shipped yet")
    }

    func testMilestoneNeedsEitherAViewOrARepositoryAndTitle() {
        let adHoc = LocalAPIRequest(command: .milestoneSummary, repository: "SampleOrg/sampleorg", milestone: "3.10.0")
        guard case .success(let query) = SavedViewAPIRequests.milestone(from: adHoc, surface: .socket) else {
            return XCTFail("expected success")
        }
        XCTAssertNil(query.viewID)
        XCTAssertEqual(query.query, "SampleOrg/sampleorg:3.10.0")

        let missing = LocalAPIRequest(command: .milestoneSummary, repository: "SampleOrg/sampleorg")
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.milestone(from: missing, surface: .socket) else {
            return XCTFail("expected invalid_request")
        }
    }

    func testListKindIsValidatedAndAllBecomesNoFilter() {
        guard case .success(let none) = SavedViewAPIRequests.listRequest(from: LocalAPIRequest(command: .viewsList)) else {
            return XCTFail("expected success")
        }
        XCTAssertNil(none)
        guard case .success(let milestone) = SavedViewAPIRequests.listRequest(
            from: LocalAPIRequest(command: .viewsList, viewKind: "milestone")
        ) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(milestone, "milestone")
        guard case .failure(.invalidRequest) = SavedViewAPIRequests.listRequest(
            from: LocalAPIRequest(command: .viewsList, viewKind: "everything")
        ) else {
            return XCTFail("expected invalid_request")
        }
    }

    // MARK: - Derived values

    func testRisksTakeTheThreeWorstAndBreakTiesDeterministically() {
        let items = [
            item(stage: .blocked, blockers: [
                blocker(.ciFailed, severity: 90), blocker(.changesRequested, severity: 80)
            ]),
            item(stage: .blocked, blockers: [
                blocker(.ciFailed, severity: 90), blocker(.mergeConflict, severity: 70)
            ]),
            item(stage: .blocked, blockers: [blocker(.ciFailed, severity: 90)]),
            item(stage: .blocked, blockers: [blocker(.stale, severity: 50)])
        ]
        let risks = SavedViewAPIRequests.risks(from: items)
        XCTAssertEqual(risks.map(\.kind), ["ci_failed", "changes_requested", "merge_conflict"])
        XCTAssertFalse(risks.contains { $0.kind == "stale" }, "the fourth kind is cut")
        XCTAssertEqual(risks.first?.count, 3)
        XCTAssertEqual(risks.first?.severity, 90)
    }

    func testTheWireSourceNamesMatchTheCollectionModel() {
        // One list, two spellings: this pins them without making the wire file depend on the model.
        XCTAssertEqual(SourceKind.allCases.map(\.rawValue), SavedViewAPISources.all)
    }

    // MARK: - Handler wiring

    func testSavedViewsCommandsWithoutAProviderReportDataUnavailable() {
        let response = LocalAPIHandler.response(
            for: LocalAPIRequest(command: .viewsList),
            snapshotProvider: { fatalError("not used") }
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "data_unavailable")
    }

    func testSavedViewsCommandsAreRoutedToTheProvider() {
        let response = LocalAPIHandler.response(
            for: LocalAPIRequest(command: .viewsList),
            snapshotProvider: { fatalError("not used") },
            savedViewsProvider: { _, command in
                XCTAssertEqual(command, .viewsList)
                return .success(views: SavedViewListPayload(views: []))
            }
        )
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.views?.views.count, 0)
    }

    func testADigestRequestDrivesTheRealRendererEndToEnd() throws {
        // The provider is production-shaped: it parses the request, renders with the real
        // renderer from filtered but untruncated data, and the CLI prints the result as-is.
        let provider: SavedViewsProvider = { request, command in
            guard command == .viewDigest,
                  case .success(let parsed) = SavedViewAPIRequests.digest(from: request, surface: .socket) else {
                return .failure(code: .invalidRequest, message: "unexpected request")
            }
            let input = SavedViewSummaryInput(
                viewID: parsed.viewID,
                viewName: "Release 3.10",
                kind: .milestone,
                generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                progress: SavedViewMilestoneProgress(
                    repository: "SampleOrg/sampleorg", title: "3.10.0", dueOn: nil,
                    mergedCount: 17, openCount: nil, closedUnmergedCount: 2
                ),
                prs: [
                    SavedViewSummaryPR(
                        repository: "SampleOrg/sampleorg", number: 1, title: "Blocked one", authorLogin: "alice",
                        url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/1")!,
                        stageRaw: "blocked", actorRaw: "me",
                        blockers: [SavedViewSummaryBlocker(kind: "ci_failed", isBlocking: true, severity: 90)],
                        updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
                    ),
                    SavedViewSummaryPR(
                        repository: "SampleOrg/sampleorg", number: 2, title: "Blocked two", authorLogin: "bob",
                        url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/2")!,
                        stageRaw: "blocked", actorRaw: "author",
                        blockers: [SavedViewSummaryBlocker(kind: "merge_conflict", isBlocking: true, severity: 80)],
                        updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
                    ),
                    // A real merge time, recent enough to appear in the merged section.
                    SavedViewSummaryPR(
                        repository: "SampleOrg/sampleorg", number: 3, title: "Landed", authorLogin: "carol",
                        url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/3")!,
                        stageRaw: "merged", actorRaw: "none", blockers: [],
                        updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                        mergedAt: Date(timeIntervalSince1970: 1_800_000_000 - 3600)
                    )
                ]
            )
            var options = SavedViewSummaryOptions(template: parsed.template)
            options.includeMerged = true
            options.limit = parsed.limit
            return .success(digest: SavedViewAPIDigest(
                markdown: SavedViewSummaryRenderer.render(input, options: options),
                generatedAt: input.generatedAt,
                template: parsed.template.rawValue
            ))
        }

        // A limit of 1 cuts the whole second group: the heading must still be there. The group
        // heading counts shown and matched, and the trailing line reports the matched total.
        let request = LocalAPIRequest(
            command: .viewDigest, viewID: "release-3-10", limit: 1, includeMerged: true, template: "release"
        )
        let response = LocalAPIHandler.response(
            for: request, snapshotProvider: { fatalError("not used") }, savedViewsProvider: provider
        )
        let markdown = try XCTUnwrap(response.digest?.markdown)
        XCTAssertTrue(markdown.contains("### Blocked (1 of 2)"), markdown)
        // Partial milestone counts: merged known, open unknown, so no percentage is invented.
        XCTAssertTrue(markdown.contains("17 merged"), markdown)
        XCTAssertFalse(markdown.contains("%"), markdown)
        XCTAssertTrue(markdown.contains("_Showing 1 of 3._"), markdown)
        XCTAssertEqual(response.digest?.template, "release")
        XCTAssertEqual(response.digest?.generatedAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testAOneDayDigestKeepsTheMergedSectionFromRealMergeTimes() throws {
        let provider: SavedViewsProvider = { request, _ in
            guard case .success(let parsed) = SavedViewAPIRequests.digest(from: request, surface: .socket) else {
                return .failure(code: .invalidRequest, message: "bad")
            }
            let pr = SavedViewSummaryPR(
                repository: "SampleOrg/sampleorg", number: 9, title: "Landed", authorLogin: "carol",
                url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/9")!,
                stageRaw: "merged", actorRaw: "none", blockers: [],
                updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                mergedAt: Date(timeIntervalSince1970: 1_800_000_000 - 2 * 24 * 3600)
            )
            let input = SavedViewSummaryInput(
                viewID: parsed.viewID, viewName: "Mine", kind: .search,
                generatedAt: Date(timeIntervalSince1970: 1_800_000_000), prs: [pr]
            )
            var options = SavedViewSummaryOptions(template: parsed.template)
            options.includeMerged = parsed.includeMerged
            return .success(digest: SavedViewAPIDigest(
                markdown: SavedViewSummaryRenderer.render(input, options: options),
                generatedAt: input.generatedAt, template: parsed.template.rawValue
            ))
        }
        let response = LocalAPIHandler.response(
            for: LocalAPIRequest(command: .viewDigest, viewID: "v", includeMerged: true, template: "standup"),
            snapshotProvider: { fatalError("not used") },
            savedViewsProvider: provider
        )
        let markdown = try XCTUnwrap(response.digest?.markdown)
        // Merged two days ago: the stage says merged, the clock says not this standup.
        XCTAssertFalse(markdown.contains("Merged in the last 24h"), markdown)
    }

    private func failureOf(_ result: Result<SavedViewQuery, SavedViewAPIRequestFailure>) -> SavedViewAPIRequestFailure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    private func valueOf(_ result: Result<SavedViewQuery, SavedViewAPIRequestFailure>) -> SavedViewQuery? {
        if case .success(let value) = result { return value }
        return nil
    }

    func testASinglePRTargetMustBeCompleteAndReal() {
        func outcome(_ request: LocalAPIRequest) -> Result<SavedViewQuery, SavedViewAPIRequestFailure> {
            SavedViewAPIRequests.query(from: request, surface: .socket)
        }
        XCTAssertEqual(
            failureOf(outcome(LocalAPIRequest(command: .viewQuery, repository: "SampleOrg/sampleorg", viewID: "v"))),
            .invalidRequest("A PR target needs both 'repository' and 'number'.")
        )
        XCTAssertEqual(
            failureOf(outcome(LocalAPIRequest(command: .viewQuery, number: 7, viewID: "v"))),
            .invalidRequest("A PR target needs both 'repository' and 'number'.")
        )
        XCTAssertEqual(
            failureOf(outcome(LocalAPIRequest(command: .viewQuery, repository: "SampleOrg/sampleorg", number: 0, viewID: "v"))),
            .invalidRequest("A PR target needs a positive 'number'.")
        )
        let complete = valueOf(outcome(LocalAPIRequest(
            command: .viewQuery, repository: "SampleOrg/sampleorg", number: 7, viewID: "v", detailLevel: "full"
        )))
        XCTAssertEqual(complete?.target, SavedViewPRTarget(repository: "SampleOrg/sampleorg", number: 7))
        XCTAssertEqual(complete?.detailLevel, .full)
    }

    func testHeavyDetailIsRefusedForAListRequest() {
        XCTAssertEqual(
            failureOf(SavedViewAPIRequests.query(
                from: LocalAPIRequest(command: .viewQuery, viewID: "v", detailLevel: "full"),
                surface: .socket
            )),
            .invalidRequest("detailLevel 'full' requires a single PR target.")
        )
    }

    func testDetailIsAttachedAlreadyCapped() {
        let checks = (1...25).map { SavedViewAPICheck(name: "c\($0)", status: "failure", url: nil) }
        let threads = (1...12).map {
            SavedViewAPIThread(path: "f\($0).swift", summary: String(repeating: "why ", count: 100), url: nil)
        }
        let detail = SavedViewAPIDetailBuilder.detail(checks: checks, threads: threads)
        XCTAssertEqual(detail.checks.items.count, 20)
        XCTAssertEqual(detail.checks.total, 25)
        XCTAssertEqual(detail.checks.truncated, true)
        XCTAssertEqual(detail.threads.items.count, 10)
        XCTAssertEqual(detail.threads.total, 12)
        XCTAssertEqual(detail.threads.truncated, true)
        // The socket and MCP share one budget, so what the socket attaches is already within it.
        XCTAssertTrue(detail.threads.items.allSatisfy { $0.summary.count <= 200 && $0.summary.hasSuffix("…") })
    }

    func testTrimmingReservesRoomForItsOwnEllipsis() {
        // 201 characters with no space to break on: taking 200 then appending "…" would be 201.
        let long = String(repeating: "x", count: 201)
        let trimmed = SavedViewAPIDetailBudget.trim(long)
        XCTAssertEqual(trimmed.count, 200)
        XCTAssertTrue(trimmed.hasSuffix("…"))
        XCTAssertEqual(trimmed, SavedViewMCPProjection.truncate(long))
        // Projecting a projection changes nothing: the second pass sees a string within budget.
        XCTAssertEqual(SavedViewAPIDetailBudget.trim(trimmed), trimmed)
        XCTAssertEqual(SavedViewMCPProjection.truncate(trimmed), trimmed)
    }

    func testTrimmingPrefersAWordBoundaryButStillFits() {
        let sentence = String(repeating: "word ", count: 60)
        let trimmed = SavedViewAPIDetailBudget.trim(sentence)
        XCTAssertLessThanOrEqual(trimmed.count, 200)
        XCTAssertTrue(trimmed.hasSuffix("…"))
        XCTAssertFalse(trimmed.hasSuffix(" …"), "the space before the ellipsis goes too")
    }

    func testATargetIsSelectedFromTheViewsMatchesWithTheViewsTotals() {
        let items = [1, 7, 9].map { number in
            SavedViewAPIItem(
                repository: "SampleOrg/sampleorg", number: number, title: "Fix \(number)", authorLogin: "alice",
                url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
                stage: "blocked", primaryActor: "me", blockers: [],
                updatedAt: Date(timeIntervalSince1970: 0)
            )
        }
        let selected = selectFrom(items: items, target: SavedViewPRTarget(repository: "sampleorg/SAMPLEORG", number: 7))
        XCTAssertEqual(selected?.items.map(\.number), [7])
        XCTAssertEqual(selected?.items.first?.repository, "SampleOrg/sampleorg")
        // The whole view's count survives; this request matched one PR.
        XCTAssertEqual(selected?.viewTotalCount, 37)
        XCTAssertEqual(selected?.matchedCount, 1)
        XCTAssertEqual(selected?.truncated, false)
    }

    func testAMissingTargetIsNotFoundWhenTheCollectionIsComplete() {
        let items = [1, 9].map { number in
            SavedViewAPIItem(
                repository: "SampleOrg/sampleorg", number: number, title: "Fix", authorLogin: "alice",
                url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
                stage: "blocked", primaryActor: "me", blockers: [],
                updatedAt: Date(timeIntervalSince1970: 0)
            )
        }
        let target = SavedViewPRTarget(repository: "SampleOrg/sampleorg", number: 7)
        XCTAssertEqual(
            failureSelecting(items: items, target: target, complete: true),
            .notFound(details: LocalAPIErrorDetails(
                viewID: "v", repository: "SampleOrg/sampleorg", number: 7, milestone: nil, cachedAt: nil, stale: nil
            ))
        )
        // Incomplete data cannot prove absence, so it is not a not-found.
        XCTAssertEqual(
            failureSelecting(items: items, target: target, complete: false),
            .dataUnavailable(details: LocalAPIErrorDetails(
                viewID: "v", repository: "SampleOrg/sampleorg", number: 7, milestone: nil, cachedAt: nil, stale: nil
            ))
        )
    }

    private func selectFrom(items: [SavedViewAPIItem], target: SavedViewPRTarget) -> SavedViewAPIViewQuery? {
        let result = SavedViewPRSelector.select(
            target: target, from: items, collectionComplete: true, viewTotalCount: 37,
            generatedAt: Date(timeIntervalSince1970: 0), view: summaryForSelection()
        )
        if case .success(let value) = result { return value }
        return nil
    }

    private func failureSelecting(
        items: [SavedViewAPIItem], target: SavedViewPRTarget, complete: Bool
    ) -> SavedViewAPIRequestFailure? {
        let result = SavedViewPRSelector.select(
            target: target, from: items, collectionComplete: complete, viewTotalCount: 37,
            generatedAt: Date(timeIntervalSince1970: 0), view: summaryForSelection()
        )
        if case .failure(let failure) = result { return failure }
        return nil
    }

    private func summaryForSelection() -> SavedViewAPISummary {
        SavedViewAPISummary(
            id: "v", name: "Mine", kind: "search", scope: "personal",
            isPinned: false, isHidden: false, totalCount: 37, blockedCount: 2,
            readyCount: 1, lastSyncedAt: nil
        )
    }

    func testAMarkdownViewListingNeverAsksForHeavyDetail() throws {
        let request = SavedViewCLI.request(for: try SavedViewCLI.parse(
            subcommand: "view", arguments: ["v", "--format", "md"]
        ))
        XCTAssertEqual(request.detailLevel, "compact")
    }

    // MARK: - Fixtures

    private func prSection(number: Int) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: .authored, repository: "SampleOrg/sampleorg", number: number,
            title: "Fix \(number)", author: "alice",
            url: "https://github.com/SampleOrg/sampleorg/pull/\(number)", state: "open",
            isDraft: false, isPinned: number == 2, hasBaseConflicts: true, unresolvedCount: 1,
            ciStatus: "failure", checkSuccessCount: 2, checkFailureCount: 1, checkPendingCount: 0,
            ciIsRunning: false, approvalCount: 1, changesRequestedCount: 0,
            myReviewStatus: nil, jiraTicket: nil,
            ciWorkflows: [LocalCIWorkflowSnapshot(name: "unit", isWorkflow: true, successCount: 2, failureCount: 1, pendingCount: 0)],
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000), mergedAt: nil
        )
    }

    /// Pinned from the encoder as it stood when this baseline was taken, and cross-checked by
    /// running the same input through the encoder at `38535fe` (before this line of work): the two
    /// outputs were byte-identical, so the fixture records the old shape, not a new one.
    static let snapshotBaseline = #"{"ok":true,"schemaVersion":2,"snapshot":{"app":{"build":"1","bundleIdentifier":"b","version":"1"},"auth":{"isAuthenticated":true,"method":"oauth","username":"alice"},"generatedAt":"2027-01-15T08:00:00Z","pullRequests":{"authored":[{"approvalCount":1,"author":"alice","changesRequestedCount":0,"checkFailureCount":1,"checkPendingCount":0,"checkSuccessCount":2,"ciIsRunning":false,"ciStatus":"failure","ciWorkflows":[{"failureCount":1,"isWorkflow":true,"name":"unit","pendingCount":0,"successCount":2}],"hasBaseConflicts":true,"id":1,"isDraft":false,"isPinned":false,"number":1,"repository":"SampleOrg\/sampleorg","section":"authored","state":"open","title":"Fix 1","unresolvedCount":1,"updatedAt":"2027-01-15T08:00:00Z","url":"https:\/\/github.com\/SampleOrg\/sampleorg\/pull\/1"}],"directMentions":[],"mentioned":[{"approvalCount":1,"author":"alice","changesRequestedCount":0,"checkFailureCount":1,"checkPendingCount":0,"checkSuccessCount":2,"ciIsRunning":false,"ciStatus":"failure","ciWorkflows":[{"failureCount":1,"isWorkflow":true,"name":"unit","pendingCount":0,"successCount":2}],"hasBaseConflicts":true,"id":3,"isDraft":false,"isPinned":false,"number":3,"repository":"SampleOrg\/sampleorg","section":"authored","state":"open","title":"Fix 3","unresolvedCount":1,"updatedAt":"2027-01-15T08:00:00Z","url":"https:\/\/github.com\/SampleOrg\/sampleorg\/pull\/3"}],"mergedLast24h":[{"approvalCount":1,"author":"alice","changesRequestedCount":0,"checkFailureCount":1,"checkPendingCount":0,"checkSuccessCount":2,"ciIsRunning":false,"ciStatus":"failure","ciWorkflows":[{"failureCount":1,"isWorkflow":true,"name":"unit","pendingCount":0,"successCount":2}],"hasBaseConflicts":true,"id":4,"isDraft":false,"isPinned":false,"number":4,"repository":"SampleOrg\/sampleorg","section":"authored","state":"open","title":"Fix 4","unresolvedCount":1,"updatedAt":"2027-01-15T08:00:00Z","url":"https:\/\/github.com\/SampleOrg\/sampleorg\/pull\/4"}],"reviewRequests":[{"approvalCount":1,"author":"alice","changesRequestedCount":0,"checkFailureCount":1,"checkPendingCount":0,"checkSuccessCount":2,"ciIsRunning":false,"ciStatus":"failure","ciWorkflows":[{"failureCount":1,"isWorkflow":true,"name":"unit","pendingCount":0,"successCount":2}],"hasBaseConflicts":true,"id":2,"isDraft":false,"isPinned":true,"number":2,"repository":"SampleOrg\/sampleorg","section":"authored","state":"open","title":"Fix 2","unresolvedCount":1,"updatedAt":"2027-01-15T08:00:00Z","url":"https:\/\/github.com\/SampleOrg\/sampleorg\/pull\/2"}]},"rateLimit":{"isLow":true,"limit":5000,"remaining":12,"resetAt":"2027-01-15T08:10:00Z"},"refresh":{"error":"boom","isLoading":false,"lastUpdated":"2027-01-15T08:00:00Z","status":"idle"},"schemaVersion":2,"summary":{"authored":3,"authoredUnresolved":2,"changesRequested":1,"ciFailing":2,"ciRunning":1,"directMentions":1,"mentioned":1,"mergedLast24h":4,"readyToMerge":1,"reviewRequests":2,"totalUnresolved":5,"waitingForMyReview":3}}}"#

    private func item(stage: PRStage, blockers: [SavedViewAPIBlocker] = []) -> SavedViewAPIItem {
        SavedViewAPIItem(
            repository: "SampleOrg/sampleorg",
            number: 1,
            title: "t",
            authorLogin: "alice",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/1")!,
            stage: stage.rawValue,
            primaryActor: NextActor.author.rawValue,
            blockers: blockers,
            updatedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func blocker(_ kind: BlockerKind, severity: Int) -> SavedViewAPIBlocker {
        SavedViewAPIBlocker(kind: kind.rawValue, isBlocking: true, severity: severity, count: nil, since: nil)
    }
}
