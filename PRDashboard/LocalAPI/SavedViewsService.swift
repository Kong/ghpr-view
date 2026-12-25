import Foundation

// MARK: - Saved Views F · app side
//
// The socket, the CLI and MCP all end up here. Three rules shape this file, and each one is a
// test:
//
// * **One evaluation per request.** A list and its digest must describe the same moment, so the
//   evaluator is called exactly once and its result is used for everything in the answer.
// * **Detail comes from the PR that was asked for.** `get_pr_blockers` names a repository and a
//   number; nothing else may be read for its checks and threads.
// * **Unknown stays unknown.** Until #18 maps these fields the app cannot know a PR's turn, merge
//   time or a milestone's counters, so they travel as unknown rather than as values inferred from
//   older fields.

/// What one round of evaluation produced. Every view arrives already evaluated with its own rules:
/// `isBlocking` and the turn differ per view, so a snapshot cannot be shared between them.
struct SavedViewsEvaluation: Equatable, Sendable {
    let generatedAt: Date
    let views: [SavedViewEvaluation]
}

struct SavedViewEvaluation: Equatable, Sendable {
    let id: String
    let name: String
    /// `builtin` | `search` | `milestone`, as the wire spells it.
    let kind: String
    /// `personal` | `team_imported`.
    let scope: String
    let isPinned: Bool
    let isHidden: Bool
    let lastSyncedAt: Date?
    let prs: [SavedViewEvaluationPR]
    /// False when this round cannot say which PRs belong to the view at all. The membership is
    /// the view's own rules: lending one view's PRs to another is not an approximation, it is
    /// the wrong answer.
    let membershipKnown: Bool
    /// Milestone views only; nil when this view is not a milestone.
    let progress: SavedViewMilestoneProgress?
    /// Sources this round could not read. Non-empty means the answer may not claim absence.
    let incompleteSources: [String]
}

/// One PR's evaluated answer, already reduced to what the view needs. Produced by the app's
/// `SavedViewsRuntime` from this pass's evidence; absent for a PR no pass evaluated.
struct SavedViewEvaluationInput: Equatable, Sendable {
    let stageRaw: String
    let actorRaw: String
    let blockers: [SavedViewAPIBlocker]
}

struct SavedViewEvaluationPR: Equatable, Sendable {
    let repository: String
    let number: Int
    let title: String
    let authorLogin: String?
    let url: URL
    /// Raw stage and turn: a value this build does not know must reach the reader unchanged.
    let stageRaw: String
    let actorRaw: String
    let blockers: [SavedViewAPIBlocker]
    let updatedAt: Date
    /// Real merge time. Without #18 this is unknown, and unknown is not "just now".
    let mergedAt: Date?
    /// This row's own CI rollup from the round's read (`SUCCESS`, `FAILURE`, …). Nil when the
    /// row was read without checks; a view-level gap does not erase a rollup this row carries.
    var ciStatus: String? = nil
}

struct SavedViewSearchInput: Equatable, Sendable {
    let query: String
    let live: Bool
    let limit: Int
}

/// One place where an app-side request becomes an answer. Injected data, no I/O of its own.
struct SavedViewsService {
    /// Called once per request, never per view.
    let evaluate: () -> SavedViewsEvaluation
    /// `cache_only` searches the local cache; live search may fail, and a failure is reported
    /// rather than replaced by stale cache.
    let search: (SavedViewSearchInput) -> Result<SavedViewAPISearch, SavedViewAPIRequestFailure>
    /// Checks and threads for exactly one PR. Called only when a request names that PR, so the
    /// cost and the scope of a detail read are both visible in the call graph.
    let detail: (SavedViewPRTarget) -> SavedViewAPIPRDetail?
    /// A real refresh, or nil when this build cannot perform one. A request that asks to refresh
    /// must never be answered with whatever happened to be in the cache.
    let refresh: (() -> Result<Void, SavedViewAPIRequestFailure>)?

    init(
        evaluate: @escaping () -> SavedViewsEvaluation,
        search: @escaping (SavedViewSearchInput) -> Result<SavedViewAPISearch, SavedViewAPIRequestFailure>,
        detail: @escaping (SavedViewPRTarget) -> SavedViewAPIPRDetail?,
        refresh: (() -> Result<Void, SavedViewAPIRequestFailure>)? = nil
    ) {
        self.evaluate = evaluate
        self.search = search
        self.detail = detail
        self.refresh = refresh
    }

    func respond(to request: LocalAPIRequest, command: LocalAPICommand) -> LocalAPIResponse {
        switch command {
        case .viewsList:
            return listViews(request)
        case .viewQuery:
            return queryView(request)
        case .milestoneSummary:
            return milestoneSummary(request)
        case .prsSearch:
            return searchPRs(request)
        case .viewDigest:
            return digest(request)
        // The profile and Team Ops commands belong to their own provider (contract v2.10 §5.1),
        // never to this one: routing them here would make Saved Views answer for a surface it
        // does not own.
        case .ping, .snapshot, .pr, .importReview, .profilesList, .profileUse, .profileCreate,
             .profileUpdate, .profileImport, .profileExport, .profileApply, .teamLoad,
             .teamBottlenecks:
            return .failure(code: .unsupportedCommand, message: "Unsupported command: \(request.command)")
        }
    }

    // MARK: - views_list

    private func listViews(_ request: LocalAPIRequest) -> LocalAPIResponse {
        switch SavedViewAPIRequests.listRequest(from: request) {
        case .failure(let failure):
            return respond(failure)
        case .success(let kind):
            let evaluation = evaluate()
            let views = evaluation.views
                .filter { kind == nil || kind == "all" || $0.kind == kind }
                .map(summary)
            return .success(views: SavedViewListPayload(views: views))
        }
    }

    private func summary(_ view: SavedViewEvaluation) -> SavedViewAPISummary {
        SavedViewAPISummary(
            id: view.id,
            name: view.name,
            kind: view.kind,
            scope: view.scope,
            isPinned: view.isPinned,
            isHidden: view.isHidden,
            // Listing configuration is always possible; stating statistics is only possible when
            // the membership is known.
            totalCount: view.membershipKnown ? view.prs.count : nil,
            blockedCount: view.membershipKnown
                ? view.prs.filter { pr in pr.blockers.contains(where: \.isBlocking) }.count
                : nil,
            readyCount: view.membershipKnown
                ? view.prs.filter { $0.stageRaw == PRStage.ready.rawValue }.count
                : nil,
            lastSyncedAt: view.lastSyncedAt
        )
    }

    // MARK: - view_query

    private func queryView(_ request: LocalAPIRequest) -> LocalAPIResponse {
        let parsed: SavedViewQuery
        switch SavedViewAPIRequests.query(from: request, surface: .socket) {
        case .failure(let failure):
            return respond(failure)
        case .success(let value):
            parsed = value
        }

        guard let viewID = parsed.viewID else {
            // This version has no ad-hoc query entry point; inventing one here would invent its
            // title and its rules too.
            return .failure(
                code: .invalidRequest,
                message: "view_query requires a saved view id in this version."
            )
        }

        let evaluation = evaluate()
        guard let view = evaluation.views.first(where: { $0.id == viewID }) else {
            return .failure(
                code: .notFound,
                message: "No view with id \(viewID)",
                details: LocalAPIErrorDetails(
                    viewID: viewID, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                )
            )
        }

        if let failure = membershipFailure(view) { return respond(failure) }
        if parsed.refresh, let failure = refreshFailure() { return respond(failure) }

        let filters: SavedViewFilters
        switch SavedViewFilters.parseResult(parsed.filters) {
        case .success(let parsedFilters):
            filters = parsedFilters
        case .failure(let failure):
            return respond(failure)
        }

        let collectionComplete = view.incompleteSources.isEmpty

        if let target = parsed.target {
            // The filters describe this answer, so the target is chosen from the filtered set.
            // A PR the filters exclude is not in this answer even though the app holds its data;
            // reading that data anyway would answer a question nobody asked.
            let matched = filtered(view, filters: filters)
            return respond(
                SavedViewPRSelector.select(
                    target: target,
                    from: matched.map { item($0, detail: nil) },
                    collectionComplete: collectionComplete,
                    viewTotalCount: view.prs.count,
                    generatedAt: evaluation.generatedAt,
                    view: summary(view),
                    // Read for this one PR, and only once the selector has matched it: the
                    // selector decides membership, this closure only fetches what it decided.
                    detail: { parsed.detailLevel == .full ? detail(target) : nil },
                    incompleteSources: view.incompleteSources
                ),
                command: .viewQuery
            )
        }

        let matched = filtered(view, filters: filters)
        let items = matched.prefix(parsed.limit).map { item($0, detail: nil) }
        return .success(viewQuery: SavedViewAPIViewQuery(
            view: summary(view),
            generatedAt: evaluation.generatedAt,
            items: Array(items),
            viewTotalCount: view.prs.count,
            matchedCount: matched.count,
            truncated: matched.count > parsed.limit,
            incompleteSources: view.incompleteSources
        ))
    }

    /// A view whose membership is unknown cannot list PRs, and cannot be summarised either.
    private func membershipFailure(_ view: SavedViewEvaluation) -> SavedViewAPIRequestFailure? {
        guard !view.membershipKnown else { return nil }
        return .dataUnavailable(details: LocalAPIErrorDetails(
            viewID: view.id, repository: nil, milestone: nil, cachedAt: nil, stale: nil
        ))
    }

    /// An explicit refresh is a request to observe now. Answering it from the cache would report
    /// a refresh that never happened.
    private func refreshFailure() -> SavedViewAPIRequestFailure? {
        guard let refresh else {
            return .dataUnavailable(details: LocalAPIErrorDetails(
                viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
            ))
        }
        switch refresh() {
        case .success: return nil
        case .failure(let failure): return failure
        }
    }

    private func filtered(_ view: SavedViewEvaluation, filters: SavedViewFilters) -> [SavedViewEvaluationPR] {
        guard !filters.isEmpty else { return view.prs }
        return view.prs.filter { pr in
            let kinds = pr.blockers.map { $0.kind }
            // An unknown stage cannot be claimed to match a stage filter.
            if !filters.stages.isEmpty {
                guard let stage = PRStage(rawValue: pr.stageRaw), filters.stages.contains(stage) else {
                    return false
                }
            }
            if !filters.blockers.isEmpty {
                guard kinds.contains(where: { filters.blockers.map(\.rawValue).contains($0) }) else {
                    return false
                }
            }
            return true
        }
    }

    private func item(_ pr: SavedViewEvaluationPR, detail: SavedViewAPIPRDetail?) -> SavedViewAPIItem {
        SavedViewAPIItem(
            repository: pr.repository,
            number: pr.number,
            title: pr.title,
            authorLogin: pr.authorLogin,
            url: pr.url,
            stage: pr.stageRaw,
            primaryActor: pr.actorRaw,
            blockers: pr.blockers,
            updatedAt: pr.updatedAt,
            detail: detail
        )
    }

    // MARK: - milestone_summary

    private func milestoneSummary(_ request: LocalAPIRequest) -> LocalAPIResponse {
        let parsed: SavedViewQuery
        switch SavedViewAPIRequests.milestone(from: request, surface: .socket) {
        case .failure(let failure):
            return respond(failure)
        case .success(let value):
            parsed = value
        }

        let evaluation = evaluate()
        // An ad-hoc `owner/repo:title` arrives as the parsed query; it is answerable only when the
        // cache already knows that milestone, and "not cached" must not look like "not there".
        let adHoc = parsed.query?.split(separator: ":", maxSplits: 1).map(String.init)
        let adHocRepository = adHoc?.first
        let adHocTitle = adHoc?.count == 2 ? adHoc?[1] : nil

        if parsed.refresh, let failure = refreshFailure() { return respond(failure) }

        // A milestone view whose counters were not read this round is unavailable, not empty.
        if let viewID = parsed.viewID, let found = evaluation.views.first(where: { $0.id == viewID }),
           found.progress == nil {
            return .failure(
                code: .dataUnavailable,
                message: "This milestone's counters have not been collected yet.",
                details: LocalAPIErrorDetails(
                    viewID: viewID, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                )
            )
        }

        // No membership gate here, on purpose. This command answers with a milestone's counters,
        // and they can be known while the member list is not: the rows are filtered locally from
        // what this build tracks, so a view naming a repository it never collected has no members
        // to show — a shape, not a failure. The answer says which through `membershipKnown`, and
        // reports no stage counts, risks or blockers rather than an empty list that would read as
        // "none". Commands that genuinely need the members (view_query, list, summaries) keep the
        // gate.

        guard let view = parsed.viewID.flatMap({ id in evaluation.views.first { $0.id == id } }),
              view.progress != nil else {
            let details = LocalAPIErrorDetails(
                viewID: parsed.viewID,
                repository: adHocRepository,
                milestone: adHocTitle,
                cachedAt: nil,
                stale: nil
            )
            if parsed.viewID != nil {
                return .failure(code: .notFound, message: "No milestone view with that id.", details: details)
            }
            return .failure(
                code: .dataUnavailable,
                message: "This milestone is not cached; it has not been collected yet.",
                details: details
            )
        }

        return .success(milestone: milestonePayload(
            view, generatedAt: evaluation.generatedAt, limit: parsed.limit
        ))
    }

    /// Counts and risks come from every PR in the view; `limit` only decides how many blocking
    /// entries are listed, so shortening the list cannot change the numbers above it.
    private func milestonePayload(
        _ view: SavedViewEvaluation, generatedAt: Date, limit: Int
    ) -> SavedViewAPIMilestone {
        let progress = view.progress
        var stageCounts: [String: Int] = [:]
        for pr in view.prs {
            stageCounts[pr.stageRaw, default: 0] += 1
        }
        return SavedViewAPIMilestone(
            generatedAt: generatedAt,
            repository: progress?.repository,
            title: progress?.title,
            dueOn: progress?.dueOn,
            // Unknown counters stay nil: a zero here would quietly move the percentage.
            mergedCount: progress?.mergedCount,
            openCount: progress?.openCount,
            closedUnmergedCount: progress?.closedUnmergedCount,
            // The counters' own reading time, and whether it has aged past the app's window.
            // `generatedAt` is when this answer was built, so the comparison uses the same clock
            // the rest of the response does.
            fetchedAt: progress?.fetchedAt,
            // The display criterion, not the fetch throttle: they are separate constants so that
            // changing how often the app reads cannot silently change what the output says.
            stale: SavedViewMilestoneCache.staleness(
                fetchedAt: progress?.fetchedAt, answeredAt: generatedAt
            ),
            membershipKnown: view.membershipKnown,
            stageCounts: stageCounts,
            risks: risks(view.prs),
            blockingPrs: Array(
                view.prs
                    .filter { pr in pr.blockers.contains(where: \.isBlocking) }
                    .prefix(limit)
                    .map { item($0, detail: nil) }
            ),
            incompleteSources: view.incompleteSources
        )
    }

    private func risks(_ prs: [SavedViewEvaluationPR]) -> [SavedViewAPIRisk] {
        var counts: [String: (count: Int, severity: Int)] = [:]
        for pr in prs {
            for blocker in pr.blockers where blocker.isBlocking {
                let existing = counts[blocker.kind] ?? (0, blocker.severity)
                counts[blocker.kind] = (existing.count + 1, max(existing.severity, blocker.severity))
            }
        }
        return counts
            .map { SavedViewAPIRisk(kind: $0.key, severity: $0.value.severity, count: $0.value.count) }
            .sorted { lhs, rhs in
                if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
                if (lhs.count ?? 0) != (rhs.count ?? 0) { return (lhs.count ?? 0) > (rhs.count ?? 0) }
                return lhs.kind < rhs.kind
            }
            .prefix(3)
            .map { $0 }
    }

    // MARK: - prs_search

    private func searchPRs(_ request: LocalAPIRequest) -> LocalAPIResponse {
        let parsed: SavedViewQuery
        switch SavedViewAPIRequests.query(from: request, surface: .socket, mode: .search) {
        case .failure(let failure):
            return respond(failure)
        case .success(let value):
            parsed = value
        }
        guard let query = parsed.query else {
            return .failure(code: .invalidRequest, message: "prs_search requires 'query'.")
        }
        switch search(SavedViewSearchInput(
            query: query,
            live: parsed.scope == .liveGitHub,
            limit: parsed.limit
        )) {
        case .success(let payload):
            return .success(search: payload)
        case .failure(let failure):
            return respond(failure)
        }
    }

    // MARK: - view_digest

    private func digest(_ request: LocalAPIRequest) -> LocalAPIResponse {
        let parsed: (viewID: String, template: SavedViewSummaryTemplate, includeMerged: Bool, limit: Int, refresh: Bool)
        switch SavedViewAPIRequests.digest(from: request, surface: .socket) {
        case .failure(let failure):
            return respond(failure)
        case .success(let value):
            parsed = value
        }

        // The same single evaluation the listing would use: a digest and a list taken now must
        // not disagree about which PRs exist or when they merged.
        let evaluation = evaluate()
        guard let view = evaluation.views.first(where: { $0.id == parsed.viewID }) else {
            return .failure(
                code: .notFound,
                message: "No view with id \(parsed.viewID)",
                details: LocalAPIErrorDetails(
                    viewID: parsed.viewID, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                )
            )
        }

        if let failure = membershipFailure(view) { return respond(failure) }
        if parsed.refresh, let failure = refreshFailure() { return respond(failure) }

        var options = SavedViewSummaryOptions(template: parsed.template)
        options.includeMerged = parsed.includeMerged
        options.limit = parsed.limit
        let markdown = SavedViewSummaryRenderer.render(summaryInput(view, generatedAt: evaluation.generatedAt), options: options)
        return .success(digest: SavedViewAPIDigest(
            markdown: markdown,
            generatedAt: evaluation.generatedAt,
            template: parsed.template.rawValue
        ))
    }

    private func summaryInput(_ view: SavedViewEvaluation, generatedAt: Date) -> SavedViewSummaryInput {
        SavedViewSummaryInput(
            viewID: view.id,
            viewName: view.name,
            kind: SavedViewKind(rawValue: view.kind) ?? .search,
            generatedAt: generatedAt,
            progress: view.progress,
            prs: view.prs.map { pr in
                SavedViewSummaryPR(
                    repository: pr.repository,
                    number: pr.number,
                    title: pr.title,
                    authorLogin: pr.authorLogin,
                    url: pr.url,
                    stageRaw: pr.stageRaw,
                    actorRaw: pr.actorRaw,
                    blockers: pr.blockers.map { blocker in
                        SavedViewSummaryBlocker(
                            kind: blocker.kind,
                            isBlocking: blocker.isBlocking,
                            severity: blocker.severity,
                            count: blocker.count,
                            since: blocker.since
                        )
                    },
                    updatedAt: pr.updatedAt,
                    mergedAt: pr.mergedAt
                )
            },
            incompleteSources: Set(view.incompleteSources.compactMap(SourceKind.init(rawValue:)))
        )
    }

    // MARK: - failure mapping

    private func respond(
        _ result: Result<SavedViewAPIViewQuery, SavedViewAPIRequestFailure>,
        command: LocalAPICommand
    ) -> LocalAPIResponse {
        switch result {
        case .success(let payload):
            return .success(viewQuery: payload)
        case .failure(let failure):
            return respond(failure)
        }
    }

    private func respond(_ failure: SavedViewAPIRequestFailure) -> LocalAPIResponse {
        switch failure {
        case .invalidRequest(let message):
            return .failure(code: .invalidRequest, message: message)
        case .invalidFilter(let value):
            return .failure(code: .invalidFilter, message: "Unknown filter: \(value)")
        case .notFound(let details):
            return .failure(code: .notFound, message: "Not found.", details: details)
        case .dataUnavailable(let details):
            return .failure(
                code: .dataUnavailable,
                message: "This data has not been collected yet.",
                details: details
            )
        }
    }
}
