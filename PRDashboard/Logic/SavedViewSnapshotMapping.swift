import Foundation

// MARK: - Saved Views · the one place a PRSnapshot is produced
//
// The evaluation engine takes a `PRSnapshot` and answers questions about one PR at a time. Until
// this file there was no producer: `PRSnapshot` existed, the engine read it, and nothing built it.
//
// Four rules shape this mapping, and each one exists because the alternative silently lies.
//
// * **Input is this pass's result, never the cache.** A cached entry carries the values of
//   whichever head it was read for. Joining those as "what this pass evaluated" would make an old
//   head's CI look like this run's evidence, and no later head comparison could repair that — the
//   entry would already claim to be current. Because the input is the pass, a PR that moved to a
//   new head simply has no `evaluated` entry, and the head change shows up on its own.
// * **No `expectedHeads` parameter.** The same reasoning removes it: head identity reaches the
//   result through "was this PR evaluated at all". A second comparison here would be a second
//   answer to one question, and two places that can disagree is how a stale value gets in.
// * **Per source: available, unmapped, or missing.** `PRSnapshot`'s defaults read as good news —
//   `.mergeable`, `.clean`, no reviewers — and the engine's only global guard is `dataIncomplete`.
//   A source that is merely forgotten therefore does not fail loudly; its default is consumed as
//   fact. Each source is asked two questions of the observation — did the read finish
//   (`isComplete`), and did it carry this source's payload — never one question for the whole bag.
//   A third answer is separated on purpose: the payload is there but *this build* does not fill
//   that source yet. Both keep the source out of the "known" column, but saying which one it is
//   is what stops a missing mapping from being read later as a failing read.
// * **One source, one criterion.** CI presence comes from this pass's capture, never from the
//   older monitor payload: the two paths are independent, and requiring both would turn valid
//   evidence into "unknown" whenever the monitor had not written its own copy.
enum SavedViewSnapshotMapping {

    /// What one pass produces, plus anything the join could not place.
    struct Result: Equatable {
        /// Keyed by `owner/repo#number`, the identifier every other layer uses.
        var snapshots: [String: PRSnapshot] = [:]
        /// Captures this pass produced for an identifier in nobody's member set. Non-empty means
        /// the join key is wrong somewhere. Reported rather than applied: a capture whose PR
        /// cannot be identified must not be attached to a different one.
        var unattributedCaptures: [String] = []
        /// Members with no display row this pass — the app's own per-PR data, which supplies title,
        /// author and link. It is a *display* source, not an evidence source: `.header`'s
        /// completeness comes from the observation, so a PR can appear here while `.header` is
        /// available. Named apart because the two would otherwise be read as one concept.
        var membersWithoutDisplayRow: [String] = []
        /// Per PR: sources whose payload this pass did deliver, but which this build does not map
        /// into the snapshot yet. They are marked incomplete — the snapshot has no values for
        /// them — and named here so "we have not written the mapping" cannot later be misread as
        /// "the read failed".
        var unmappedSources: [String: Set<SourceKind>] = [:]
    }

    /// - Parameters:
    ///   - pass: this pass's summary — `evaluated` and `considered`. One pass covers every view's
    ///     members, so this is per *pass*, not per view: the trust decision a PR gets must not
    ///     depend on which view asked for it.
    ///   - headers: the app's own per-PR data. It supplies identity and the fields a view shows;
    ///     it is not evidence that this pass read the PR, which the observation decides.
    ///   - observations: this pass's observations, one per PR, with per-source completeness.
    ///   - members: the identifiers this pass was asked about, across all views. Resolve members
    ///     first, then match captures to them; matching before filtering would report every
    ///     unrequested capture as an error.
    static func snapshots(
        pass: SavedViewsRefreshSummary,
        headers: [LocalPRSnapshot],
        observations: [MonitorPRObservation],
        /// Per PR: this pass' Ready-timeline answer, keyed by identifier. Absent means the pass did
        /// not attempt it, which is not the same as an attempt that failed — the two become
        /// different snapshot states, so a reader can tell "we never look" from "we looked and
        /// could not see".
        readyForReview: [String: MonitorReadyForReviewCapture] = [:],
        members: Set<String>
    ) -> Result {
        let headerByIdentifier = Dictionary(
            headers.map { (identifier(for: $0.repository, number: $0.number), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let observationByIdentifier = Dictionary(
            observations.map { ($0.reference.identifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var result = Result()
        for identifier in members.sorted() {
            let header = headerByIdentifier[identifier]
            if header == nil { result.membersWithoutDisplayRow.append(identifier) }
            let observation = observationByIdentifier[identifier]

            var snapshot = base(identifier: identifier, header: header, observation: observation)
            let capture = pass.evaluated[identifier]
            snapshot.rollupState = capture.flatMap(\.rollupState).flatMap(Self.checkState)
            // `evaluationChecks` is the GraphQL rollup itself — it already contains the checks that
            // hang under a workflow; the REST jobs read only adds detail. An empty array is a
            // valid result ("this PR has no checks"), so there is nothing to fall back to: falling
            // back to the display list would fill a PR the pass evaluated nothing for, make
            // `checksReadable` true, and let the engine judge CI on evidence it was not given.
            let rawChecks = capture?.evaluationChecks ?? []
            let mappedChecks = rawChecks.compactMap(Self.checkSnapshot)
            snapshot.checks = mappedChecks

            // The two timeline fields are written together or not at all. The engine reads the time
            // first, so a time without the flag is *used* (**not** dropped) — one field alone would
            // therefore look right for the event cell and wrong everywhere the query failed. The
            // flag without a time is the dangerous half: it tells the engine the query ran and found
            // nothing, which starts the SLA at `createdAt`. Writing them from one capture is what
            // keeps the pair from describing two different reads.
            // The creation time is a fact about the PR, not about the query: it is written whenever
            // a head-checked response carried it, however the timeline answer turned out. Whether it
            // may be *used* as an SLA start is `PRSnapshot.reviewStartAt`'s decision, and that rule
            // asks `timelineInspected` first — so carrying it here cannot start a clock by itself.
            snapshot.createdAt = readyForReview[identifier]?.createdAt

            if let ready = readyForReview[identifier], ready.isComplete {
                snapshot.timelineInspected = true
                snapshot.readyForReviewAt = ready.readyForReviewAt
            } else {
                snapshot.timelineInspected = false
                snapshot.readyForReviewAt = nil
            }

            var gaps: Set<SourceKind> = []
            var unmapped: Set<SourceKind> = []
            for source in SourceKind.allCases {
                let state: Availability
                if source == .timeline {
                    // Three states, and only the last is a gap:
                    // - no capture ⇒ this pass did not ask; `timelineInspected == false` already
                    //   says so, and a second mark for one fact is how the two drift apart;
                    // - a complete capture ⇒ answered, whether or not it found an event;
                    // - an incomplete capture ⇒ asked and not answered. That is a gap, so a
                    //   reader can see the SLA was skipped for want of data rather than because
                    //   the PR never became ready. `.timeline` stays out of `mergeDecisionSources`,
                    //   so this gap cannot change a merge verdict.
                    if let ready = readyForReview[identifier], !ready.isComplete {
                        gaps.insert(source)
                    }
                    continue
                }
                if source == .ci {
                    state = ciAvailability(
                        identifier: identifier, pass: pass,
                        checksReadable: mappedChecks.count == rawChecks.count
                    )
                } else if let kind = monitorSource(source),
                          sourceHasPayload(source, observation: observation),
                          let payload = observation?.observation(for: kind)?.payload {
                    // `available` is decided by the assignment, so a mapping cannot advertise a
                    // source it does not fill, and filling one cannot leave it in the gap column.
                    state = fill(
                        source, payload: payload, observedHead: observation?.capturedHeadOID,
                        into: &snapshot
                    )
                } else {
                    state = .missing
                }
                switch state {
                case .available: continue
                case .unmapped:
                    unmapped.insert(source)
                    gaps.insert(source)
                case .missing, .untrusted, .incomplete:
                    gaps.insert(source)
                }
            }
            applyHumanActivity(to: &snapshot, observation: observation, gaps: gaps)
            snapshot.incompleteSources = gaps
            result.snapshots[identifier] = snapshot
            if !unmapped.isEmpty { result.unmappedSources[identifier] = unmapped }
        }

        // Members are resolved first, so what is left over here is genuinely unattributable.
        result.unattributedCaptures = pass.evaluated.keys.filter { !members.contains($0) }.sorted()
        return result
    }

    private enum Availability {
        case available
        /// The read delivered it; this build does not map it yet.
        case unmapped
        /// The payload is there, but a field this build needs is absent from it. Distinct from
        /// `unmapped` (we do map this source) and from `untrusted` (the read met its own rules).
        ///
        /// For the gap set this is equivalent to `missing` today: both only insert the source. The
        /// difference is diagnostic, and nothing consumes it yet — do not go looking for that
        /// consumer, and do not let the two drift into meaning different things either.
        case incomplete
        /// This pass never produced the thing: not read, the read did not finish, no payload.
        case missing
        /// It was there, and this pass's own requirement for trusting it was not met.
        case untrusted
    }

    /// CI is the one source the payload path does not answer: presence and trust both come from
    /// this pass's capture, and the monitor's own `payload.ci` is deliberately not consulted — it is
    /// the older path's copy, and requiring it would report valid evidence as unknown whenever the
    /// monitor had not written one.
    private static func ciAvailability(
        identifier: String,
        pass: SavedViewsRefreshSummary,
        checksReadable: Bool
    ) -> Availability {
        guard pass.evaluated[identifier] != nil else { return .missing }
        // A check whose state this build cannot read means the CI answer is unknown, however
        // healthy the capture looked; dropping it silently would narrow the evidence.
        return pass.ciTrusted(identifier) && checksReadable ? .available : .untrusted
    }

    @discardableResult
    private static func fill(
        _ source: SourceKind,
        payload: MonitorSourcePayload,
        observedHead: String?,
        into snapshot: inout PRSnapshot
    ) -> Availability {
        switch source {
        case .header:
            guard let header = payload.header else { return .incomplete }
            snapshot.state = header.state
            snapshot.isDraft = header.isDraft
            snapshot.updatedAt = header.updatedAt
            snapshot.mergeable = mergeableState(header.mergeable)
            snapshot.mergeStateStatus = mergeStateStatus(header.mergeStateStatus)
            snapshot.reviewDecision = header.reviewDecision.flatMap(reviewDecision)
            snapshot.headOID = header.headOID ?? observedHead ?? unknownHead
            // `"UNKNOWN"` is a state GitHub reports while it computes the answer — we know the
            // mergeability is being worked out, so it is not a gap. A missing field is a different
            // statement: this read did not carry it, and both would otherwise land on `.unknown`
            // with nothing downstream able to tell them apart.
            let carriesMergeFields = header.mergeable != nil && header.mergeStateStatus != nil
            return carriesMergeFields ? .available : .incomplete
        case .reviews:
            guard payload.reviews != nil else { return .incomplete }
            // Only GitHub's resolution counts as evidence. The generic review list cannot say
            // which verdicts survived a dismissal — a dismissal names one review, and the same
            // reviewer may hold another — so folding it locally answers a question it was not
            // given the data for. Without the resolution this source is a gap, even when the
            // history happens to contain no dismissal at all: "no dismissal seen" is not
            // "these are the standing verdicts".
            guard let opinionated = payload.latestOpinionatedReviews else { return .incomplete }
            snapshot.latestReviewerStates = latestVerdicts(opinionated)
            snapshot.latestChangesRequestedAt = latestChangesRequested(opinionated)
            return .available
        case .reviewThreads:
            guard let threads = payload.reviewThreads else { return .incomplete }
            snapshot.reviewThreads = threads.map(threadSnapshot)
            return .available
        case .reviewRequests:
            guard let requests = payload.reviewRequests else { return .incomplete }
            snapshot.requestedReviewerLogins = Set(requests.requests.filter { $0.targetType == .user }.map(\.login))
            // A team request is a fact of its own; the engine must not route work to the viewer
            // on the strength of a team slug this build never resolves.
            snapshot.hasTeamReviewRequest = requests.requests.contains { $0.targetType == .team }
            return .available
        case .conversationComments:
            // `PRSnapshot` has no field for conversation comments: the engine never reads them, so
            // there is nothing to fill and nothing to claim. The read did finish, though, so this
            // is not a gap either — a gap would say the data is missing when it is not.
            return .available
        case .ci, .timeline:
            // Handled outside the payload path: CI comes from this pass's capture, and the
            // timeline is not collected at all.
            return .unmapped
        }
    }

    /// The latest human touch this pass can actually point at.
    ///
    /// Only sources that were fully read contribute: an incomplete comment read cannot say there
    /// was no later comment, so its silence is not evidence of inactivity. Bots are excluded by the
    /// same rule the monitor uses — their pushes and comments keep a PR looking alive.
    ///
    /// Commits are deliberately absent: the monitor's timeline is not collected here, so a push is
    /// not something this mapping can see. The consequence is worth naming — a PR kept alive only
    /// by pushes will still look stalled until the timeline is mapped.
    private static func applyHumanActivity(
        to snapshot: inout PRSnapshot,
        observation: MonitorPRObservation?,
        gaps: Set<SourceKind>
    ) {
        var latest: (Date, HumanActivitySource)?

        func consider(_ date: Date?, _ source: HumanActivitySource) {
            guard let date else { return }
            if let latest, latest.0 >= date { return }
            latest = (date, source)
        }

        if !gaps.contains(.conversationComments) {
            let comments = observation?.observation(for: .conversationComments)?.payload?.conversationComments ?? []
            for comment in comments where !PRActivityEngine.isBotLogin(comment.author) {
                consider(comment.lastEditedAt ?? comment.createdAt, .comment)
            }
        }
        if !gaps.contains(.reviews) {
            let reviews = observation?.observation(for: .reviews)?.payload?.reviews ?? []
            for review in reviews where !PRActivityEngine.isBotLogin(review.author) {
                consider(review.submittedAt, .review)
            }
        }
        if !gaps.contains(.reviewThreads) {
            let threads = observation?.observation(for: .reviewThreads)?.payload?.reviewThreads ?? []
            for thread in threads {
                for comment in thread.comments where !PRActivityEngine.isBotLogin(comment.author) {
                    consider(comment.lastEditedAt ?? comment.createdAt, .comment)
                }
            }
        }

        guard let latest else { return }
        snapshot.lastHumanActivityAt = latest.0
        snapshot.lastHumanActivitySource = latest.1
    }

    /// Two questions per source, never one per bag: did this source's read finish, and did it
    /// carry this source's payload.
    private static func sourceHasPayload(_ source: SourceKind, observation: MonitorPRObservation?) -> Bool {
        guard let observation,
              let kind = monitorSource(source),
              let record = observation.observation(for: kind),
              record.isComplete,
              let payload = record.payload else { return false }
        switch source {
        case .header: return payload.header != nil
        case .reviews: return payload.reviews != nil
        case .conversationComments: return payload.conversationComments != nil
        case .reviewThreads: return payload.reviewThreads != nil
        case .reviewRequests: return payload.reviewRequests != nil
        case .ci, .timeline: return false
        }
    }

    private static func monitorSource(_ source: SourceKind) -> MonitorSourceKind? {
        switch source {
        case .header: return .header
        case .reviews: return .reviews
        case .conversationComments: return .conversationComments
        case .reviewThreads: return .reviewThreads
        case .reviewRequests: return .reviewRequests
        case .ci: return .ci
        case .timeline: return nil
        }
    }

    /// Empty string is the model's own way of saying the head is unknown (`PRSnapshot.headOID`
    /// is a `String`, and no code reads it as "missing"). Left as-is rather than filled with a
    /// plausible commit: the engine does not consult it today, and a wrong head reads as a fact.
    private static let unknownHead = ""

    private static func identifier(for repository: String, number: Int) -> String {
        "\(repository)#\(number)"
    }

    // MARK: - The snapshot

    private static func base(
        identifier: String,
        header: LocalPRSnapshot?,
        observation: MonitorPRObservation?
    ) -> PRSnapshot {
        var snapshot = PRSnapshot()
        if let header {
            snapshot.repo = header.repository
            snapshot.number = header.number
            snapshot.state = PRState(rawValue: header.state) ?? .open
            snapshot.isDraft = header.isDraft
            // An empty author is "not collected", not an account name.
            snapshot.authorLogin = header.author.isEmpty ? nil : header.author
            snapshot.updatedAt = header.updatedAt
        } else if let parsed = parse(identifier) {
            // The PR exists — this pass was asked about it — so it stays in the result even
            // without a header, carrying only its identity.
            snapshot.repo = parsed.repo
            snapshot.number = parsed.number
        }

        // Fields that come from the header payload are filled by `fill(.header, …)`, so the
        // criterion and the values cannot come from different places. The head is seeded from the
        // collector's own observation and overwritten when the payload names one.
        snapshot.headOID = observation?.capturedHeadOID ?? unknownHead
        return snapshot
    }


    private static func checkSnapshot(_ check: MonitorCheckRun) -> CheckSnapshot? {
        guard let state = checkState(check) else { return nil }
        return CheckSnapshot(
            id: check.id, name: check.name, state: state,
            isRequired: check.isRequired, detailsURL: check.url, completedAt: check.completedAt
        )
    }

    /// `nil` for a conclusion this build does not know. Returning a nearby state would report an
    /// unknown outcome as a decided one, and the caller turns `nil` into "CI not trustworthy".
    private static func checkState(_ check: MonitorCheckRun) -> CheckState? {
        guard check.status.uppercased() == "COMPLETED" else { return .pending }
        guard let conclusion = check.conclusion?.uppercased() else { return nil }
        switch conclusion {
        case "SUCCESS": return .success
        case "SKIPPED": return .skipped
        case "NEUTRAL": return .neutral
        case "FAILURE", "ACTION_REQUIRED": return .failure
        case "TIMED_OUT": return .timedOut
        case "CANCELLED", "STALE": return .cancelled
        case "STARTUP_FAILURE": return .error
        default: return nil
        }
    }

    private static func checkState(_ raw: String) -> CheckState? {
        CheckState(rawValue: raw.lowercased())
    }


    // MARK: - Reviews and threads

    /// The latest opinionated verdict per reviewer, folded from the generic review list.
    ///
    /// This is a local approximation of GitHub's `latestOpinionatedReviews`, not the same thing:
    /// a dismissal targets one specific review, so "the reviewer's latest review is DISMISSED"
    /// does not imply they hold no verdict — they may still hold another. The fold therefore does
    /// not try to model dismissal at all. Its presence is reported instead (see `fill(.reviews:)`),
    /// because a local guess about which objections still stand is exactly the kind of plausible
    /// answer this line of work keeps having to withdraw.
    private static func latestVerdicts(_ reviews: [MonitorReview]) -> [String: ReviewerVerdict] {
        var latestByAuthor: [String: MonitorReview] = [:]
        for review in reviews {
            guard let author = review.author, verdict(review.state) != nil else { continue }
            if let existing = latestByAuthor[author],
               (existing.submittedAt ?? .distantPast) > (review.submittedAt ?? .distantPast) { continue }
            latestByAuthor[author] = review
        }
        var result: [String: ReviewerVerdict] = [:]
        for (author, review) in latestByAuthor {
            guard let decision = verdict(review.state) else { continue }
            result[author] = ReviewerVerdict(
                state: decision, submittedAt: review.submittedAt, commitOID: review.commitOID
            )
        }
        return result
    }

    /// Only defined while the reviewer's latest verdict still stands as a rejection, which is the
    /// condition the engine checks before ageing the objection.
    private static func latestChangesRequested(_ reviews: [MonitorReview]) -> [String: Date] {
        var result: [String: Date] = [:]
        for (author, verdict) in latestVerdicts(reviews) where verdict.state == .changesRequested {
            result[author] = verdict.submittedAt ?? .distantPast
        }
        return result
    }

    private static func verdict(_ raw: String) -> PRReviewDecision? {
        switch raw.uppercased() {
        case "APPROVED": return .approved
        case "CHANGES_REQUESTED": return .changesRequested
        default: return nil
        }
    }

    private static func threadSnapshot(_ thread: MonitorReviewThread) -> ReviewThreadSnapshot {
        let last = thread.comments.max { $0.createdAt < $1.createdAt }
        return ReviewThreadSnapshot(
            id: thread.id,
            isResolved: thread.isResolved,
            isOutdated: thread.isOutdated,
            // Every comment bot-written is what the engine's "ignore bot-only threads" rule keys
            // on. An empty thread cannot be bot-only: there is no author evidence for it.
            isBotOnly: !thread.comments.isEmpty && thread.comments.allSatisfy { PRActivityEngine.isBotLogin($0.author) },
            lastCommentAuthor: last?.author,
            lastCommentAt: last?.createdAt,
            url: last?.url
        )
    }

    /// `UNKNOWN` is a state GitHub really reports while it computes the answer. Folding it into
    /// `.mergeable` would turn "still computing" into the best possible answer.
    private static func mergeableState(_ raw: String?) -> MergeableState {
        switch raw?.uppercased() {
        case "MERGEABLE": return .mergeable
        case "CONFLICTING": return .conflicting
        default: return .unknown
        }
    }

    private static func mergeStateStatus(_ raw: String?) -> MergeStateStatus {
        switch raw?.uppercased() {
        case "CLEAN": return .clean
        case "DIRTY": return .dirty
        case "BEHIND": return .behind
        case "BLOCKED": return .blocked
        case "UNSTABLE": return .unstable
        case "DRAFT": return .draft
        case "HAS_HOOKS": return .hasHooks
        default: return .unknown
        }
    }

    private static func reviewDecision(_ raw: String) -> PRReviewDecision? {
        switch raw.uppercased() {
        case "APPROVED": return .approved
        case "CHANGES_REQUESTED": return .changesRequested
        case "REVIEW_REQUIRED": return .reviewRequired
        default: return nil
        }
    }

    private static func parse(_ identifier: String) -> (repo: String, number: Int)? {
        guard let hash = identifier.lastIndex(of: "#"),
              let number = Int(identifier[identifier.index(after: hash)...]), number > 0 else { return nil }
        return (String(identifier[..<hash]), number)
    }
}
