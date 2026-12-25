import XCTest
@testable import PRDashboard

/// The mapping is where a pass's evidence becomes something the engine can judge per PR.
/// These tests fix the three answers that are easy to get wrong in the same way: a PR whose join
/// failed must not disappear, a gap must not read as emptiness, and one PR's trouble must not
/// travel to another.
final class SavedViewSnapshotMappingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func header(
        number: Int,
        repository: String = "SampleOrg/sampleorg",
        state: String = "open",
        mergedAt: Date? = nil
    ) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: .authored, repository: repository, number: number,
            title: "Fix \(number)", author: "alice",
            url: "https://github.com/\(repository)/pull/\(number)", state: state,
            isDraft: false, isPinned: false, hasBaseConflicts: false, unresolvedCount: 0,
            ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
            ciIsRunning: false, approvalCount: 0, changesRequestedCount: 0,
            myReviewStatus: nil, jiraTicket: nil, ciWorkflows: nil,
            updatedAt: t0, mergedAt: mergedAt
        )
    }

    private func check(_ id: String, conclusion: String?, status: String = "COMPLETED", required: Bool? = true) -> MonitorCheckRun {
        MonitorCheckRun(
            id: id, origin: .actionsJob, name: id, workflowName: "CI", runID: "9", runAttempt: 1,
            headOID: "sha1", status: status, conclusion: conclusion, url: nil,
            startedAt: nil, completedAt: nil, isRequired: required, databaseID: 1
        )
    }

    private func capture(
        nodeID: String,
        checks: [MonitorCheckRun] = [],
        incomplete: MonitorIncompleteReason? = nil,
        rollup: String? = nil
    ) -> MonitorCICapture {
        MonitorCICapture(
            prNodeID: nodeID, headOID: "sha1", rollupState: rollup,
            checks: checks, evaluationChecks: checks,
            incompleteReason: incomplete, requirednessUnavailable: false
        )
    }

    private func summary(_ captures: [String: MonitorCICapture]) -> SavedViewsRefreshSummary {
        var summary = SavedViewsRefreshSummary()
        summary.evaluated = captures
        summary.considered = Set(captures.keys)
        return summary
    }

    func testTwoNormalPRsKeepTheirOwnIdentityAndNeitherIsMarkedForCI() {
        let first = "SampleOrg/sampleorg#42", second = "SampleOrg/sampleorg#43"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([
                first: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")]),
                second: capture(nodeID: "PR_43", checks: [check("unit", conclusion: "SUCCESS")]),
            ]),
            headers: [header(number: 42), header(number: 43)],
            observations: [],
            members: [first, second]
        )

        XCTAssertEqual(Set(result.snapshots.keys), [first, second], "a wrong join key would show up here as a missing PR")
        XCTAssertEqual(result.snapshots[first]?.number, 42)
        XCTAssertEqual(result.snapshots[second]?.number, 43)
        XCTAssertEqual(result.unattributedCaptures, [])
        XCTAssertEqual(result.membersWithoutDisplayRow, [])
        for identifier in [first, second] {
            XCTAssertFalse(result.snapshots[identifier]!.incompleteSources.contains(.ci),
                           "both reads were trusted; marking either would be the key bug")
        }
    }

    func testAMergeTimeReachesTheSnapshotOnlyOnAMergedPR() {
        let merged = "SampleOrg/sampleorg#42", unmerged = "SampleOrg/sampleorg#43"
        let mergeTime = t0.addingTimeInterval(3_600)
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([
                merged: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")]),
                unmerged: capture(nodeID: "PR_43", checks: [check("unit", conclusion: "SUCCESS")]),
            ]),
            headers: [
                header(number: 42, state: "MERGED", mergedAt: mergeTime),
                // A closed-but-unmerged PR still carries whatever the read said; §4.6 says a merge
                // time only means something on a merged PR, so the mapping must not copy it.
                header(number: 43, state: "CLOSED", mergedAt: mergeTime),
            ],
            observations: [],
            members: [merged, unmerged]
        )

        XCTAssertEqual(result.snapshots[merged]?.mergedAt, mergeTime)
        XCTAssertNil(result.snapshots[unmerged]?.mergedAt, "a closed PR has no merge time on screen")
        XCTAssertEqual(result.snapshots[merged]?.state, .merged)
    }

    func testAnUnmergedPRNeverGetsAMergeTimeEvenIfTheReadReportsOne() {
        let identifier = "SampleOrg/sampleorg#42"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])]),
            headers: [header(number: 42, state: "OPEN", mergedAt: t0)],
            observations: [],
            members: [identifier]
        )
        XCTAssertNil(result.snapshots[identifier]?.mergedAt)
    }

    func testAnUntrustedCaptureMarksOnlyItsOwnPR() {
        let bad = "SampleOrg/sampleorg#42", good = "SampleOrg/sampleorg#43"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([
                bad: capture(nodeID: "PR_42",
                             incomplete: MonitorIncompleteReason(kind: .rateLimited, statusCode: 429, detail: "later")),
                good: capture(nodeID: "PR_43", checks: [check("unit", conclusion: "SUCCESS")]),
            ]),
            headers: [header(number: 42), header(number: 43)],
            observations: [],
            members: [bad, good]
        )

        XCTAssertTrue(result.snapshots[bad]!.incompleteSources.contains(.ci))
        XCTAssertFalse(result.snapshots[good]!.incompleteSources.contains(.ci))
        XCTAssertTrue(result.snapshots[bad]!.dataIncomplete, "a CI gap changes the merge verdict, so it must be visible")
    }

    func testATrustedReadWithNoChecksIsAConclusionNotAGap() {
        let identifier = "SampleOrg/sampleorg#42"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [])]),
            headers: [header(number: 42)],
            observations: [],
            members: [identifier]
        )

        XCTAssertEqual(result.snapshots[identifier]?.checks, [])
        XCTAssertFalse(result.snapshots[identifier]!.incompleteSources.contains(.ci),
                       "'no CI' is an answer; the mark would turn it into 'unknown'")
    }

    func testAMemberWithoutAHeaderStaysInTheResultAndSaysSo() {
        let identifier = "SampleOrg/sampleorg#42"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42")]),
            headers: [],
            observations: [],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]
        XCTAssertNotNil(snapshot, "dropping it would remove the PR from its views without saying so")
        XCTAssertEqual(snapshot?.repo, "SampleOrg/sampleorg")
        XCTAssertEqual(snapshot?.number, 42)
        XCTAssertTrue(snapshot!.incompleteSources.contains(.header))
        XCTAssertEqual(result.membersWithoutDisplayRow, [identifier])
    }

    func testACaptureForAMemberNobodyAskedForIsReportedAndNotApplied() {
        let asked = "SampleOrg/sampleorg#42", stray = "SampleOrg/sampleorg#99"
        var pass = summary([asked: capture(nodeID: "PR_42"), stray: capture(nodeID: "PR_99")])
        pass.considered = [asked]
        let result = SavedViewSnapshotMapping.snapshots(
            pass: pass,
            headers: [header(number: 42), header(number: 99)],
            observations: [],
            members: [asked]
        )

        XCTAssertEqual(result.unattributedCaptures, [stray])
        XCTAssertNil(result.snapshots[stray], "an unidentifiable capture must not be attached to someone else")
        XCTAssertEqual(Set(result.snapshots.keys), [asked])
    }

    func testTheHeadAndChecksComeFromThisPass() {
        let identifier = "SampleOrg/sampleorg#42"
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: [],
            capturedHeadOID: "shaCurrent",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42",
                                               checks: [check("unit", conclusion: "FAILURE")],
                                               rollup: "failure")]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]!
        XCTAssertEqual(snapshot.headOID, "shaCurrent")
        XCTAssertEqual(snapshot.rollupState, .failure)
        XCTAssertEqual(snapshot.checks.map(\.name), ["unit"])
        XCTAssertEqual(snapshot.checks.first?.state, .failure)
    }

    func testAnUnknownHeadIsLeftEmptyRatherThanGuessed() {
        let identifier = "SampleOrg/sampleorg#42"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42")]),
            headers: [header(number: 42)],
            observations: [],
            members: [identifier]
        )

        XCTAssertEqual(result.snapshots[identifier]?.headOID, "", "empty is this model's way of saying 'unknown'")
    }

    func testACheckWithAConclusionThisBuildCannotReadMakesCINotTrustworthy() {
        let identifier = "SampleOrg/sampleorg#42"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42",
                                               checks: [check("unit", conclusion: "SOMETHING_NEW")])]),
            headers: [header(number: 42)],
            observations: [],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]!
        XCTAssertEqual(snapshot.checks, [], "an unreadable state is not shown as a decided one")
        XCTAssertTrue(snapshot.incompleteSources.contains(.ci),
                      "and dropping it silently would narrow the evidence")
    }

    /// The engine has one global gate: `dataIncomplete` closes over `mergeDecisionSources`. Both
    /// `BlockerEngine` checks that read an incomplete set directly are `.ci` and `.reviews` — the
    /// other three are only ever enforced through that gate. So a source that is merely forgotten
    /// does not fail loudly; the struct's default for it ("mergeable", "no reviewers") is read as
    /// a fact and the PR can be promoted. The invariant therefore has to be checked over the whole
    /// set, one shape per source, and it has to iterate the set itself: whoever adds a sixth
    /// decision source gets a red test instead of a silently happier engine.
    func testEveryDecisionSourceThatIsUnavailableIsReportedAsAGap() {
        let identifier = "SampleOrg/sampleorg#42"
        for kind in PRSnapshot.mergeDecisionSources {
            let shapes = inputShapes(identifier: identifier, unavailable: kind)
            let result = SavedViewSnapshotMapping.snapshots(
                pass: shapes.pass, headers: shapes.headers,
                observations: shapes.observations, members: [identifier]
            )

            let sources = result.snapshots[identifier]!.incompleteSources
            XCTAssertTrue(sources.contains(kind),
                          "\(kind) was unavailable this pass, so its default must not be read as a fact")
            // One direction only: a source can be present and still untrusted (a capture whose
            // requiredness is unknown), which is why this is not an equality.
            XCTAssertTrue(sources.isSuperset(of: PRSnapshot.mergeDecisionSources.subtracting(shapes.available)),
                          "every source this shape could not supply must be marked")
        }
    }

    /// One input shape per unavailable source, built from the real inputs the layer reads —
    /// not from an "availability" parameter the mapping does not have, which would only test the
    /// parameter's plumbing.
    private func inputShapes(
        identifier: String, unavailable kind: SourceKind
    ) -> (pass: SavedViewsRefreshSummary, headers: [LocalPRSnapshot], observations: [MonitorPRObservation], available: Set<SourceKind>) {
        let headers = kind == .header ? [] : [header(number: 42)]
        let captures: [String: MonitorCICapture] = kind == .ci ? [:] : [identifier: capture(nodeID: "PR_42")]
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: monitorObservations(unavailable: kind),
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        var available: Set<SourceKind> = PRSnapshot.mergeDecisionSources
        available.remove(kind)
        return (summary(captures), headers, [observation], available)
    }

    private func monitorObservations(unavailable kind: SourceKind) -> [MonitorSourceObservation] {
        return MonitorSourceKind.allCases.compactMap { source -> MonitorSourceObservation? in
            guard monitorSource(source) != kind else { return nil }
            return MonitorSourceObservation(
                source: source, isComplete: true, incompleteReason: nil,
                payload: payload(for: source), observedAt: t0
            )
        }
    }

    private func monitorSource(_ source: MonitorSourceKind) -> SourceKind {
        switch source {
        case .header: return .header
        case .reviews: return .reviews
        case .conversationComments: return .conversationComments
        case .reviewThreads: return .reviewThreads
        case .reviewRequests: return .reviewRequests
        case .ci: return .ci
        }
    }

    /// A full payload for one source, so "available" in the shape table means what it says.
    private func payload(for source: MonitorSourceKind) -> MonitorSourcePayload {
        switch source {
        case .header:
            return MonitorSourcePayload(header: MonitorHeaderSnapshot(
                state: .open, isDraft: false, title: "Fix 42", url: nil, headOID: "sha1",
                baseRefName: "master", headRefName: "topic", updatedAt: t0, isArchived: false,
                mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: nil,
                headRefOID: "sha1"
            ))
        case .reviews:
            return MonitorSourcePayload(reviews: [], latestOpinionatedReviews: [])
        case .conversationComments:
            return MonitorSourcePayload(conversationComments: [])
        case .reviewThreads:
            return MonitorSourcePayload(reviewThreads: [])
        case .reviewRequests:
            return MonitorSourcePayload(reviewRequests: MonitorReviewRequestSnapshot(requests: [], events: []))
        case .ci:
            return MonitorSourcePayload(ci: nil)
        }
    }

    /// Jonathan's case: a valid capture with the monitor's own CI copy absent must stay trusted.
    /// The two paths are independent, and demanding both would turn real evidence into "unknown".
    func testAValidCaptureWithoutTheMonitorCopyOfCIIsStillTrusted() {
        let identifier = "SampleOrg/sampleorg#42"
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload(for: source), observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )

        XCTAssertFalse(result.snapshots[identifier]!.incompleteSources.contains(.ci),
                       "the capture is this pass's evidence; the monitor's payload.ci is not required")
    }

    /// The pass's evidence is `evaluationChecks` — the GraphQL rollup, which already contains the
    /// checks hanging under a workflow. The display list is a different thing, and reading it when
    /// the rollup is empty would fill a PR nothing was evaluated for.
    func testTheEvidenceIsTheRollupNotTheDisplayList() {
        let identifier = "SampleOrg/sampleorg#42"

        var rollupOnly = capture(nodeID: "PR_42")
        rollupOnly.checks = []
        rollupOnly.evaluationChecks = [check("from-rollup", conclusion: "FAILURE")]
        let first = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: rollupOnly]), headers: [header(number: 42)],
            observations: [], members: [identifier]
        )
        XCTAssertEqual(first.snapshots[identifier]?.checks.map(\.name), ["from-rollup"])
        XCTAssertFalse(first.snapshots[identifier]!.incompleteSources.contains(.ci))

        // The other direction is the one that matters: an empty rollup is a conclusion, so the
        // display list must not flow in and turn it into "we have evidence".
        var displayOnly = capture(nodeID: "PR_42")
        displayOnly.checks = [check("from-display", conclusion: "SUCCESS")]
        displayOnly.evaluationChecks = []
        let second = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: displayOnly]), headers: [header(number: 42)],
            observations: [], members: [identifier]
        )
        XCTAssertEqual(second.snapshots[identifier]?.checks, [], "an empty rollup stays empty")
        XCTAssertFalse(second.snapshots[identifier]!.incompleteSources.contains(.ci),
                       "and it is a conclusion, not a gap")
    }

    /// `"UNKNOWN"` is GitHub saying it is still computing; a missing field is this read not
    /// carrying it. Both land on `.unknown`, so only the mapping can keep them apart.
    func testAComputingMergeStateIsNotAGapButAMissingFieldIs() {
        let identifier = "SampleOrg/sampleorg#42"

        var computing = payload(for: .header)
        computing.header?.mergeable = "UNKNOWN"
        computing.header?.mergeStateStatus = "UNKNOWN"
        let first = map(identifier: identifier, headerPayload: computing)
        XCTAssertEqual(first.snapshots[identifier]?.mergeStateStatus, .unknown)
        XCTAssertFalse(first.snapshots[identifier]!.incompleteSources.contains(.header),
                       "GitHub told us the answer is pending; that is knowledge, not a gap")

        var absent = payload(for: .header)
        absent.header?.mergeable = nil
        absent.header?.mergeStateStatus = nil
        let second = map(identifier: identifier, headerPayload: absent)
        XCTAssertEqual(second.snapshots[identifier]?.mergeStateStatus, .unknown)
        XCTAssertTrue(second.snapshots[identifier]!.incompleteSources.contains(.header),
                      "a field this read did not carry is an evidence gap")
    }

    private func map(
        identifier: String,
        headerPayload: MonitorSourcePayload,
        reviews: MonitorSourcePayload? = nil
    ) -> SavedViewSnapshotMapping.Result {
        var sourceObservations = [MonitorSourceObservation(
            source: .header, isComplete: true, incompleteReason: nil,
            payload: headerPayload, observedAt: t0
        )]
        if let reviews {
            sourceObservations.append(MonitorSourceObservation(
                source: .reviews, isComplete: true, incompleteReason: nil,
                payload: reviews, observedAt: t0
            ))
        }
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: sourceObservations,
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        return SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )
    }

    /// `available` is decided where the values are written, so these two assertions must agree:
    /// the source is not a gap, and the snapshot really carries what the payload said. If they can
    /// disagree, the engine judges on `.mergeable`/`.clean` while the PR is called known.
    func testAKnownSourceIsOneWhoseValuesAreActuallyCarried() {
        let identifier = "SampleOrg/sampleorg#42"
        var headerPayload = payload(for: .header)
        headerPayload.header?.headOID = "shaFromPayload"
        headerPayload.header?.mergeable = "CONFLICTING"
        headerPayload.header?.mergeStateStatus = "BEHIND"
        headerPayload.header?.reviewDecision = "CHANGES_REQUESTED"
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: [MonitorSourceObservation(
                source: .header, isComplete: true, incompleteReason: nil,
                payload: headerPayload, observedAt: t0
            )],
            capturedHeadOID: "shaObserved",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42")]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]!
        XCTAssertFalse(snapshot.incompleteSources.contains(.header))
        XCTAssertEqual(snapshot.mergeable, .conflicting, "the values, not the defaults")
        XCTAssertEqual(snapshot.mergeStateStatus, .behind)
        XCTAssertEqual(snapshot.reviewDecision, .changesRequested)
        XCTAssertEqual(snapshot.headOID, "shaFromPayload", "the payload names the head, the observation only seeds it")
    }

    /// The other half of the same rule: with no observation the source is a gap, and the defaults
    /// stay beneath it — which is exactly why the gap has to be reported.
    func testWithoutAnObservationTheSourceIsAGapRatherThanAnEmptyTruth() {
        let identifier = "SampleOrg/sampleorg#42"
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42")]),
            headers: [header(number: 42)],
            observations: [],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]!
        XCTAssertTrue(snapshot.incompleteSources.contains(.header))
        XCTAssertEqual(snapshot.mergeable, .mergeable, "the default is still there — the gap is what stops it being read")
        XCTAssertTrue(snapshot.dataIncomplete)
    }

    /// The set identity the three reasons add up to. Declared here rather than read from the
    /// implementation: a list that lives in the code can quietly absorb a fourth reason, which is
    /// how "we have not mapped it" and "we could not read it" become one thing again.
    func testGapsAreExactlyMissingPlusUntrustedPlusUnmapped() {
        let identifier = "SampleOrg/sampleorg#42"
        // This build maps .header and .ci; the rest of the decision set is not mapped yet.
        // Every decision source is mapped now. The term stays in the identity so a future source
        // that arrives unmapped still has a place to be counted.
        let unmapped: Set<SourceKind> = []
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload(for: source), observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        func snapshot(_ captures: [String: MonitorCICapture]) -> (PRSnapshot, Set<SourceKind>) {
            let result = SavedViewSnapshotMapping.snapshots(
                pass: summary(captures), headers: [header(number: 42)],
                observations: [observation], members: [identifier]
            )
            return (result.snapshots[identifier]!, result.unmappedSources[identifier] ?? [])
        }

        // Nothing missing, nothing untrusted: the gaps are exactly the unmapped ones.
        let (clean, reported) = snapshot([identifier: capture(nodeID: "PR_42", checks: [])])
        XCTAssertEqual(reported.intersection(PRSnapshot.mergeDecisionSources), unmapped)
        XCTAssertEqual(clean.incompleteSources.intersection(PRSnapshot.mergeDecisionSources), unmapped,
                       "missing ∪ untrusted ∪ unmapped, with the first two empty")

        // Now one untrusted source, and the identity still holds term by term.
        var untrustedCapture = capture(nodeID: "PR_42", checks: [])
        untrustedCapture.requirednessUnavailable = true
        let (degraded, _) = snapshot([identifier: untrustedCapture])
        let untrusted: Set<SourceKind> = [.ci]
        let missing: Set<SourceKind> = []
        XCTAssertEqual(degraded.incompleteSources.intersection(PRSnapshot.mergeDecisionSources),
                       missing.union(untrusted).union(unmapped),
                       "a degraded requiredness is untrusted, not missing")
    }

    /// With every source delivered, nothing is a gap. This is the shape the engine needs before
    /// it can call a PR ready, so it is the positive half of everything above.
    func testAFullyObservedPRAccountsForEverySource() {
        let identifier = "SampleOrg/sampleorg#42"
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload(for: source), observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]!
        XCTAssertEqual(snapshot.incompleteSources, [], "every source was read and carried its payload")
        XCTAssertFalse(snapshot.dataIncomplete)
        XCTAssertEqual(result.unmappedSources[identifier] ?? [], [])
    }

    /// The positive half that has been missing all along: with every source delivered and the CI
    /// green, the engine's own judgement of this snapshot is `ready`. It is the only test here that
    /// exercises the engine rather than the mapping, and it is what makes the gap tests meaningful.
    func testOldActivityCannotEstablishInactivityWhenAnActivitySourceHasAGap() throws {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        let oldReview = t0.addingTimeInterval(-7 * 24 * 60 * 60)
        reviews.reviews = [MonitorReview(
            id: "R1", author: "bob", authorNodeID: nil, state: "COMMENTED", body: "Review note",
            url: nil, submittedAt: oldReview, commitOID: "sha1"
        )]
        let comments = MonitorSourcePayload(conversationComments: [MonitorConversationComment(
            id: "C1", author: "alice", authorNodeID: nil, body: "Discussion note",
            url: nil, createdAt: oldReview, lastEditedAt: nil
        )])
        let activity: [MonitorSourceKind: MonitorSourcePayload] = [.reviews: reviews, .conversationComments: comments]

        func snapshot(missing: MonitorSourceKind? = nil, partial: MonitorSourceKind? = nil) throws -> PRSnapshot {
            let observation = MonitorPRObservation(
                prNodeID: "PR_42", reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
                observations: MonitorSourceKind.allCases.filter { $0 != missing }.map { source in
                    MonitorSourceObservation(source: source, isComplete: source != partial, incompleteReason: nil,
                                             payload: activity[source] ?? payload(for: source), observedAt: t0)
                },
                capturedHeadOID: "sha1", capturedAt: t0
            )
            let pending = check("unit", conclusion: nil, status: "IN_PROGRESS")
            let result = SavedViewSnapshotMapping.snapshots(
                pass: summary([identifier: capture(nodeID: "PR_42", checks: [pending])]),
                headers: [header(number: 42)], observations: [observation], members: [identifier]
            )
            return try XCTUnwrap(result.snapshots[identifier])
        }

        func isStale(_ snapshot: PRSnapshot) -> Bool {
            let assessment = BlockerEngine.evaluate(pr: snapshot, rules: BlockerRules(), viewer: ViewerContext(login: "viewer"),
                                                    now: t0, calendar: Calendar(identifier: .gregorian))
            return assessment.blockers.contains { $0.kind == .stale }
        }

        let complete = try snapshot()
        XCTAssertEqual(complete.lastHumanActivityAt, oldReview)
        XCTAssertTrue(isStale(complete))

        let sources: [(MonitorSourceKind, SourceKind)] = [
            (.conversationComments, .conversationComments), (.reviews, .reviews), (.reviewThreads, .reviewThreads)
        ]
        for (monitorSource, source) in sources {
            for incomplete in [try snapshot(missing: monitorSource), try snapshot(partial: monitorSource)] {
                XCTAssertTrue(incomplete.incompleteSources.contains(source), "\(source)")
                XCTAssertNil(incomplete.lastHumanActivityAt, "\(source)")
                XCTAssertFalse(isStale(incomplete), "\(source)")
            }
        }
    }

    func testAFullyObservedGreenPRIsJudgedReady() {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        let approval = MonitorReview(
            id: "R1", author: "bob", authorNodeID: nil, state: "APPROVED", body: "",
            url: nil, submittedAt: t0, commitOID: "sha1"
        )
        reviews.reviews = [approval]
        reviews.latestOpinionatedReviews = [approval]
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: source == .reviews ? reviews : payload(for: source), observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )
        let snapshot = result.snapshots[identifier]!

        let assessment = BlockerEngine.evaluate(
            pr: snapshot, rules: BlockerRules(), viewer: ViewerContext(login: "viewer"),
            now: t0, calendar: Calendar(identifier: .gregorian)
        )
        XCTAssertEqual(assessment.stage, .ready, "blockers: \(assessment.blockers.map(\.kind))")
    }

    /// The same snapshot with one gap in a decision source must not be judged ready — that is what
    /// the whole gap machinery is for, stated in the engine's own vocabulary.
    func testTheSamePRWithOneGapIsNotJudgedReady() {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        let approval = MonitorReview(
            id: "R1", author: "bob", authorNodeID: nil, state: "APPROVED", body: "",
            url: nil, submittedAt: t0, commitOID: "sha1"
        )
        reviews.reviews = [approval]
        reviews.latestOpinionatedReviews = [approval]
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            // The reviews read did not finish this pass.
            observations: MonitorSourceKind.allCases.compactMap { source -> MonitorSourceObservation? in
                guard source != .reviews else { return nil }
                return MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload(for: source), observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )
        let snapshot = result.snapshots[identifier]!
        XCTAssertTrue(snapshot.incompleteSources.contains(.reviews))

        let assessment = BlockerEngine.evaluate(
            pr: snapshot, rules: BlockerRules(), viewer: ViewerContext(login: "viewer"),
            now: t0, calendar: Calendar(identifier: .gregorian)
        )
        XCTAssertNotEqual(assessment.stage, .ready, "an absent reviews read must not read as 'nobody objected'")
    }

    /// Three regression assertions for the head check on the separate resolution request, taken
    /// end to end because each layer can look fine while the pair is not: the review read finished,
    /// its payload survives, Saved Views still records a gap, and the gap reaches the rule that
    /// would otherwise claim nobody had reviewed.
    func testAResolutionFromAnotherHeadCostsTheGapAndNotTheReviewRead() {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        reviews.reviews = [MonitorReview(
            id: "R1", author: "bob", authorNodeID: nil, state: "APPROVED", body: "",
            url: nil, submittedAt: t0, commitOID: "sha1"
        )]
        // The second request answered for a different head, so its resolution is not this pass's.
        reviews.latestOpinionatedReviews = nil
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: source == .reviews ? reviews : payload(for: source), observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )
        var snapshot = result.snapshots[identifier]!

        XCTAssertTrue(snapshot.incompleteSources.contains(.reviews),
                      "without a resolution for this head, which verdicts stand is unknown")
        XCTAssertTrue(snapshot.latestReviewerStates.isEmpty,
                      "and the fold is not written in its place")
        XCTAssertFalse(snapshot.incompleteSources.contains(.ci),
                       "the review read itself finished; nothing else is demoted")

        // Long enough that the staleness rule would fire if it were allowed to: ten days, so that
        // dropping the weekend still leaves well over the default 24h.
        snapshot.createdAt = t0.addingTimeInterval(-240 * 3600)
        snapshot.readyForReviewAt = nil
        // Without a completed timeline there is no honest start and the rule stays silent for a
        // reason of its own — which would make the assertion below true without testing anything.
        snapshot.timelineInspected = true
        let assessment = BlockerEngine.evaluate(
            pr: snapshot, rules: BlockerRules(), viewer: ViewerContext(login: "viewer"),
            now: t0, calendar: Calendar(identifier: .gregorian)
        )
        XCTAssertFalse(assessment.blockers.contains { $0.kind == .unassignedReview },
                       "an unread review source cannot prove nobody reviewed: \(assessment.blockers.map(\.kind))")
    }

    /// Jonathan's acceptance for the wiring, stated at the engine: take the input that reaches
    /// `ready` and remove one decision source at a time. Every removal must cost the ready stage,
    /// and the loop iterates the set so a sixth source is covered the day it appears.
    func testRemovingAnyOneDecisionSourceCostsTheReadyStage() {
        let identifier = "SampleOrg/sampleorg#42"
        for removed in PRSnapshot.mergeDecisionSources {
            var reviews = payload(for: .reviews)
            reviews.reviews = [MonitorReview(
                id: "R1", author: "bob", authorNodeID: nil, state: "APPROVED", body: "",
                url: nil, submittedAt: t0, commitOID: "sha1"
            )]
            let observations = MonitorSourceKind.allCases.compactMap { source -> MonitorSourceObservation? in
                guard monitorSource(source) != removed else { return nil }
                let payload = source == .reviews ? reviews : payload(for: source)
                return MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload, observedAt: t0
                )
            }
            var pass = summary([identifier: capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")])])
            if removed == .ci { pass.evaluated = [:] }
            let observation = MonitorPRObservation(
                prNodeID: "PR_42",
                reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
                observations: observations, capturedHeadOID: "sha1", capturedAt: t0
            )
            let snapshot = SavedViewSnapshotMapping.snapshots(
                pass: pass, headers: [header(number: 42)],
                observations: [observation], members: [identifier]
            ).snapshots[identifier]!

            XCTAssertTrue(snapshot.incompleteSources.contains(removed),
                          "\(removed) was removed from the input, so it must be a gap")
            let assessment = BlockerEngine.evaluate(
                pr: snapshot, rules: BlockerRules(), viewer: ViewerContext(login: "viewer"),
                now: t0, calendar: Calendar(identifier: .gregorian)
            )
            XCTAssertNotEqual(assessment.stage, .ready,
                              "\(removed) missing must not still read as ready")
        }
    }

    func testTheLatestVerdictPerReviewerWinsAndDismissalsAreNotVerdicts() {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        reviews.latestOpinionatedReviews = [
            MonitorReview(id: "R1", author: "bob", authorNodeID: nil, state: "CHANGES_REQUESTED",
                          body: "", url: nil, submittedAt: t0, commitOID: "sha1"),
            MonitorReview(id: "R2", author: "bob", authorNodeID: nil, state: "APPROVED",
                          body: "", url: nil, submittedAt: t0.addingTimeInterval(60), commitOID: "sha2"),
            MonitorReview(id: "R3", author: "carol", authorNodeID: nil, state: "CHANGES_REQUESTED",
                          body: "", url: nil, submittedAt: t0, commitOID: "sha1"),
            MonitorReview(id: "R4", author: "dave", authorNodeID: nil, state: "DISMISSED",
                          body: "", url: nil, submittedAt: t0, commitOID: "sha1"),
        ]
        let result = map(identifier: identifier, headerPayload: payload(for: .header), reviews: reviews)

        let snapshot = result.snapshots[identifier]!
        XCTAssertEqual(snapshot.latestReviewerStates["bob"]?.state, .approved, "the later approval replaces the objection")
        XCTAssertEqual(snapshot.latestReviewerStates["carol"]?.state, .changesRequested)
        XCTAssertNil(snapshot.latestReviewerStates["dave"], "a dismissed review was withdrawn; it is not a verdict")
        XCTAssertNil(snapshot.latestChangesRequestedAt["bob"], "and bob's objection is no longer standing")
        XCTAssertNotNil(snapshot.latestChangesRequestedAt["carol"])
    }

    /// Without GitHub's resolution the generic list is not evidence, and that holds even when the
    /// history happens to contain no dismissal: "no dismissal seen" is not "these are the standing
    /// verdicts". Nothing is borrowed from the fold to fill the gap either.
    func testWithoutGithubsResolutionTheReviewsSourceIsAGapRatherThanAFold() {
        let identifier = "SampleOrg/sampleorg#42"
        for states in [["CHANGES_REQUESTED"], ["CHANGES_REQUESTED", "DISMISSED"], ["APPROVED"]] {
            var reviews = payload(for: .reviews)
            reviews.latestOpinionatedReviews = nil
            reviews.reviews = states.enumerated().map { index, state in
                MonitorReview(id: "R\(index)", author: "bob", authorNodeID: nil, state: state,
                              body: "", url: nil, submittedAt: t0, commitOID: "sha1")
            }
            let result = map(identifier: identifier, headerPayload: payload(for: .header), reviews: reviews)

            let snapshot = result.snapshots[identifier]!
            XCTAssertTrue(snapshot.incompleteSources.contains(.reviews),
                          "\(states) without a resolution is still not evidence")
            XCTAssertTrue(snapshot.latestReviewerStates.isEmpty,
                          "and the fold's reading is not smuggled in as a value")
            XCTAssertTrue(snapshot.latestChangesRequestedAt.isEmpty)
        }
    }

    /// An explicitly empty resolution is a real answer: nobody holds a verdict.
    func testAnEmptyResolutionIsAKnownAnswerNotAGap() {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        reviews.reviews = [MonitorReview(id: "R1", author: "bob", authorNodeID: nil, state: "DISMISSED",
                                         body: "", url: nil, submittedAt: t0, commitOID: "sha1")]
        reviews.latestOpinionatedReviews = []
        let result = map(identifier: identifier, headerPayload: payload(for: .header), reviews: reviews)

        let snapshot = result.snapshots[identifier]!
        XCTAssertFalse(snapshot.incompleteSources.contains(.reviews))
        XCTAssertTrue(snapshot.latestReviewerStates.isEmpty, "GitHub says nobody holds one")
    }

    /// With GitHub's own resolution captured, a dismissal no longer costs the source: the answer
    /// to "which verdicts stand" comes from the connection that actually knows.
    func testGitHubsOwnResolutionReplacesTheLocalFoldAndCostsNoGap() {
        let identifier = "SampleOrg/sampleorg#42"
        var reviews = payload(for: .reviews)
        reviews.reviews = [
            MonitorReview(id: "R1", author: "bob", authorNodeID: nil, state: "CHANGES_REQUESTED",
                          body: "", url: nil, submittedAt: t0, commitOID: "sha1"),
            MonitorReview(id: "R2", author: "bob", authorNodeID: nil, state: "DISMISSED",
                          body: "", url: nil, submittedAt: t0.addingTimeInterval(60), commitOID: "sha1"),
            MonitorReview(id: "R3", author: "carol", authorNodeID: nil, state: "APPROVED",
                          body: "", url: nil, submittedAt: t0, commitOID: "sha1"),
        ]
        // bob's objection was withdrawn; carol's approval stands.
        reviews.latestOpinionatedReviews = [
            MonitorReview(id: "R3", author: "carol", authorNodeID: nil, state: "APPROVED",
                          body: "", url: nil, submittedAt: t0, commitOID: "sha1"),
        ]
        let result = map(identifier: identifier, headerPayload: payload(for: .header), reviews: reviews)

        let snapshot = result.snapshots[identifier]!
        XCTAssertFalse(snapshot.incompleteSources.contains(.reviews),
                       "the source is complete: the connection answered the question")
        XCTAssertEqual(snapshot.latestReviewerStates["carol"]?.state, .approved)
        XCTAssertNil(snapshot.latestReviewerStates["bob"], "his objection was withdrawn, and GitHub says so")
        XCTAssertNil(snapshot.latestChangesRequestedAt["bob"])
    }

    func testBotOnlyThreadsAndTeamRequestsAreKeptAsTheirOwnFacts() {
        let identifier = "SampleOrg/sampleorg#42"
        var threads = payload(for: .reviewThreads)
        threads.reviewThreads = [
            MonitorReviewThread(id: "T1", isResolved: false, isOutdated: false, path: "a.swift", line: 1,
                                comments: [MonitorThreadComment(id: "c1", reviewID: nil, author: "ci-bot[bot]",
                                                                authorNodeID: nil, body: "", url: nil,
                                                                createdAt: t0, lastEditedAt: nil, replyToID: nil,
                                                                path: nil, line: nil)]),
            MonitorReviewThread(id: "T2", isResolved: false, isOutdated: false, path: "b.swift", line: 2,
                                comments: [MonitorThreadComment(id: "c2", reviewID: nil, author: "bob",
                                                                authorNodeID: nil, body: "", url: nil,
                                                                createdAt: t0, lastEditedAt: nil, replyToID: nil,
                                                                path: nil, line: nil)]),
        ]
        var requests = payload(for: .reviewRequests)
        requests.reviewRequests = MonitorReviewRequestSnapshot(requests: [
            MonitorReviewRequest(id: "Q1", targetType: .user, login: "bob", nodeID: nil, isViewer: false, requestedAt: t0),
            MonitorReviewRequest(id: "Q2", targetType: .team, login: "sampleorg/core", nodeID: nil, isViewer: false, requestedAt: t0),
        ], events: [])
        let observation = MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: source == .reviewThreads ? threads : (source == .reviewRequests ? requests : payload(for: source)),
                    observedAt: t0
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
        let result = SavedViewSnapshotMapping.snapshots(
            pass: summary([identifier: capture(nodeID: "PR_42", checks: [])]),
            headers: [header(number: 42)],
            observations: [observation],
            members: [identifier]
        )

        let snapshot = result.snapshots[identifier]!
        XCTAssertEqual(snapshot.reviewThreads.map(\.id), ["T1", "T2"])
        XCTAssertEqual(snapshot.reviewThreads.first?.isBotOnly, true, "every comment came from a bot")
        XCTAssertEqual(snapshot.reviewThreads.last?.isBotOnly, false)
        XCTAssertEqual(snapshot.requestedReviewerLogins, ["bob"], "a team slug is not a user login")
        XCTAssertTrue(snapshot.hasTeamReviewRequest)
    }
}

// MARK: - Ready for review

/// The Ready timeline is one extra request whose answer decides one SLA. These cells go through
/// `SavedViewSnapshotMapping` on purpose: `base()` starts from a fresh `PRSnapshot()` and copies
/// fields by name, so a snapshot built by hand would prove nothing about whether the mapping
/// carries the pair down.
final class SavedViewReadyForReviewMappingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let identifier = "SampleOrg/sampleorg#42"

    private func header() -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: 42, section: .authored, repository: "SampleOrg/sampleorg", number: 42,
            title: "Fix 42", author: "alice",
            url: "https://github.com/SampleOrg/sampleorg/pull/42", state: "open",
            isDraft: false, isPinned: false, hasBaseConflicts: false, unresolvedCount: 0,
            ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
            ciIsRunning: false, approvalCount: 0, changesRequestedCount: 0,
            myReviewStatus: nil, jiraTicket: nil, ciWorkflows: nil,
            updatedAt: t0, mergedAt: nil
        )
    }

    /// A pass whose header, reviews and review requests all came back complete — the counter-example
    /// that keeps the Ready answer from being read as "the whole snapshot is thin".
    private func observation(reviews: [MonitorReview]? = []) -> MonitorPRObservation {
        func source(_ kind: MonitorSourceKind, _ payload: MonitorSourcePayload) -> MonitorSourceObservation {
            MonitorSourceObservation(
                source: kind, isComplete: true, incompleteReason: nil, payload: payload, observedAt: t0
            )
        }
        return MonitorPRObservation(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42),
            observations: [
                source(.header, MonitorSourcePayload(header: MonitorHeaderSnapshot(
                    state: .open, isDraft: false, title: "Fix 42",
                    url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/42"), headOID: "sha1",
                    baseRefName: "master", headRefName: "topic", updatedAt: t0, isArchived: false,
                    mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: nil,
                    headRefOID: "sha1"
                ))),
                source(.reviews, MonitorSourcePayload(reviews: reviews, latestOpinionatedReviews: reviews)),
                source(.conversationComments, MonitorSourcePayload(conversationComments: [])),
                source(.reviewThreads, MonitorSourcePayload(reviewThreads: [])),
                source(.reviewRequests, MonitorSourcePayload(
                    reviewRequests: MonitorReviewRequestSnapshot(requests: [], events: [])
                )),
                source(.ci, MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [], rollupState: "SUCCESS"))),
            ],
            capturedHeadOID: "sha1",
            capturedAt: t0
        )
    }

    /// The pass evaluated this PR's CI with no checks worth reporting: a complete read and a real
    /// conclusion, so any `dataIncomplete` below comes from the Ready answer alone.
    private func pass() -> SavedViewsRefreshSummary {
        var summary = SavedViewsRefreshSummary()
        let capture = MonitorCICapture(
            prNodeID: "PR_42", headOID: "sha1", rollupState: "SUCCESS",
            checks: [], evaluationChecks: [], incompleteReason: nil, requirednessUnavailable: false
        )
        summary.evaluated = [identifier: capture]
        summary.considered = [identifier]
        return summary
    }

    private func map(
        ready: [String: MonitorReadyForReviewCapture],
        reviews: [MonitorReview]? = []
    ) -> (SavedViewSnapshotMapping.Result, PRSnapshot?) {
        let result = SavedViewSnapshotMapping.snapshots(
            pass: pass(),
            headers: [header()],
            observations: [observation(reviews: reviews)],
            readyForReview: ready,
            members: [identifier]
        )
        return (result, result.snapshots[identifier])
    }

    /// Answered with an event: the pair is written, and the time is that event's.
    func testAnAnsweredEventSetsBothFields() {
        let at = t0.addingTimeInterval(3_600)
        let (_, snapshot) = map(ready: [
            identifier: MonitorReadyForReviewCapture(readyForReviewAt: at, isComplete: true, reason: nil)
        ])
        XCTAssertEqual(snapshot?.readyForReviewAt, at)
        XCTAssertEqual(snapshot?.timelineInspected, true)
        XCTAssertEqual(snapshot?.incompleteSources.contains(.timeline), false)
    }

    /// Answered and empty: `inspected` true **and** no time. Asserted as a pair — writing only the
    /// flag would let the engine fall back to `createdAt`, and writing neither would drop the PR's
    /// SLA as if the answer had never come.
    func testAnAnsweredEmptyTimelineIsInspectedAndHasNoTime() {
        let (_, snapshot) = map(ready: [
            identifier: MonitorReadyForReviewCapture(readyForReviewAt: nil, isComplete: true, reason: nil)
        ])
        XCTAssertEqual(snapshot?.timelineInspected, true)
        XCTAssertNil(snapshot?.readyForReviewAt)
        XCTAssertEqual(snapshot?.incompleteSources.contains(.timeline), false, "an empty answer is an answer")
    }

    /// Attempted and not answered: unknown, not empty. Both halves matter — no invented time, and
    /// the gap is visible so a skipped SLA is not mistaken for "this PR never became ready".
    func testAFailedAttemptIsUnknownAndVisible() {
        let (_, snapshot) = map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: nil,
                isComplete: false,
                reason: MonitorIncompleteReason(kind: .rateLimited, statusCode: 403, detail: nil)
            )
        ])
        XCTAssertEqual(snapshot?.timelineInspected, false, "a failed read is not an answer")
        XCTAssertNil(snapshot?.readyForReviewAt)
        XCTAssertEqual(snapshot?.incompleteSources.contains(.timeline), true, "the gap must be visible")
        XCTAssertEqual(snapshot?.dataIncomplete, false,
                       "a timeline gap must not change a merge verdict: `.timeline` is not a merge source")
    }

    /// Not attempted: the old state, unchanged. No gap, because nothing was asked for — a mark here
    /// would report every pass that does not evaluate Saved Views as a failed Ready read.
    func testAnUnattemptedPassLeavesTheTimelineUnmarked() {
        let (_, snapshot) = map(ready: [:])
        XCTAssertEqual(snapshot?.timelineInspected, false)
        XCTAssertNil(snapshot?.readyForReviewAt)
        XCTAssertEqual(snapshot?.incompleteSources.contains(.timeline), false)
    }

    /// The two identifier spellings must agree. The Ready capture is keyed by
    /// `PullRequestReference.identifier` in acquisition and looked up by the mapping's own
    /// `"\(repository)#\(number)"`; if either changes, a failed answer is silently downgraded to
    /// "never asked", which is the one state that must not appear by accident.
    func testTheTwoIdentifierSpellingsAgree() {
        for (repository, number) in [("SampleOrg/sampleorg", 42), ("owner/repo.with-dots", 7)] {
            let reference = PullRequestReference(
                owner: String(repository.split(separator: "/")[0]),
                repo: String(repository.split(separator: "/")[1]),
                number: number
            )
            XCTAssertEqual(reference.identifier, "\(repository)#\(number)")
        }
    }

    /// Class-level, not cell-level: every snapshot this mapping produces must satisfy
    /// "a time implies the flag". The per-cell assertions prove each branch right; this one proves
    /// no branch can produce the illegal combination, which is the shape the engine would read as
    /// a legitimate start time.
    func testNoProducedSnapshotEverCarriesATimeWithoutTheFlag() {
        let captures: [MonitorReadyForReviewCapture] = [
            MonitorReadyForReviewCapture(readyForReviewAt: t0, isComplete: true, reason: nil),
            MonitorReadyForReviewCapture(readyForReviewAt: nil, isComplete: true, reason: nil),
            MonitorReadyForReviewCapture(
                readyForReviewAt: nil, isComplete: false,
                reason: MonitorIncompleteReason(kind: .headChanged, statusCode: nil, detail: nil)
            ),
            // The input that makes this invariant able to fail. Grading never returns a date with
            // `isComplete: false`, so without this capture every other input lets a mapping that
            // wrote the two fields independently pass by accident — the assertion was green on it
            // while the write it is meant to catch was in place.
            MonitorReadyForReviewCapture(
                readyForReviewAt: t0, isComplete: false,
                reason: MonitorIncompleteReason(kind: .headChanged, statusCode: nil, detail: nil)
            ),
        ]
        var snapshots: [PRSnapshot] = map(ready: [:]).0.snapshots.values.map { $0 }
        if let unattempted = snapshots.first { snapshots = [unattempted] } else { XCTFail("no snapshot") }
        for ready in captures {
            for snapshot in map(ready: [identifier: ready]).0.snapshots.values {
                snapshots.append(snapshot)
            }
        }
        for snapshot in snapshots {
            XCTAssertFalse(
                snapshot.readyForReviewAt != nil && !snapshot.timelineInspected,
                "a dated Ready without the inspected flag would be read as a real start time"
            )
        }
    }

    /// The same illegal capture, seen as a cell rather than as one input to the loop above:
    /// grading never emits a dated-but-incomplete capture, and if one reaches the mapping the three
    /// products of that path must all hold — no date, no flag, and a `.timeline` gap. Asserting only
    /// the two fields would let "forgot the gap" through silently.
    func testADatedButIncompleteCaptureProducesNoTimeNoFlagAndAGap() throws {
        let snapshot = try XCTUnwrap(map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: t0, createdAt: t0.addingTimeInterval(-3_600), isComplete: false,
                reason: MonitorIncompleteReason(kind: .headChanged, statusCode: nil, detail: nil)
            )
        ]).1)
        XCTAssertNil(snapshot.readyForReviewAt, "an incomplete answer carries no usable event")
        XCTAssertFalse(snapshot.timelineInspected)
        XCTAssertNil(snapshot.reviewStartAt)
        XCTAssertTrue(snapshot.incompleteSources.contains(.timeline))
    }

    // MARK: Through the engine

    /// The claim this whole field pair exists for: a Ready answer that found no event lets the SLA
    /// start at the PR's creation time, and that time is only usable because the Ready response
    /// itself carried it on a head it had proved. Everything here enters through the mapping — no
    /// hand-built `PRSnapshot`, whose defaults would answer for the mapping.
    func testAnAnsweredEmptyTimelineStartsTheReviewSlaAtTheCreationTimeItCarried() throws {
        let createdAt = t0.addingTimeInterval(-100 * 3_600)
        let snapshot = try XCTUnwrap(map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: nil, createdAt: createdAt, isComplete: true, reason: nil
            )
        ]).1)
        XCTAssertEqual(snapshot.createdAt, createdAt, "the creation time came with the answer, not the row")

        let assessment = evaluate(snapshot)
        let claim = assessment.blockers.first { $0.kind == .unassignedReview }
        XCTAssertNotNil(claim, "a 100h-old PR with a complete, empty timeline has nobody reviewing it")
        XCTAssertEqual(claim?.since, createdAt, "the wait is measured from the creation time")
    }

    /// Same answer, but the response carried no creation time: there is no honest start, so the
    /// claim is skipped. This is the cell that keeps the fallback from inventing one.
    func testAnAnsweredEmptyTimelineWithoutACreationTimeSkipsTheSla() throws {
        let snapshot = try XCTUnwrap(map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: nil, createdAt: nil, isComplete: true, reason: nil
            )
        ]).1)
        XCTAssertTrue(snapshot.timelineInspected)
        XCTAssertNil(snapshot.createdAt)
        XCTAssertNil(evaluate(snapshot).blockers.first { $0.kind == .unassignedReview })
    }

    /// A ready event newer than the creation time wins: the wait starts when the PR became ready,
    /// not when it was opened.
    func testAReadyEventOverridesAnOlderCreationTime() throws {
        let createdAt = t0.addingTimeInterval(-100 * 3_600)
        let readyAt = t0.addingTimeInterval(-2 * 3_600)
        let snapshot = try XCTUnwrap(map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: readyAt, createdAt: createdAt, isComplete: true, reason: nil
            )
        ]).1)
        XCTAssertEqual(snapshot.readyForReviewAt, readyAt)
        XCTAssertNil(
            evaluate(snapshot).blockers.first { $0.kind == .unassignedReview },
            "two hours is inside the 24h window; the 100h creation time must not be used"
        )
    }

    /// A failed answer carries neither time, so nothing starts — and the gap says why.
    func testAFailedReadyAnswerNeverStartsTheSla() throws {
        let snapshot = try XCTUnwrap(map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: nil, createdAt: nil, isComplete: false,
                reason: MonitorIncompleteReason(kind: .headChanged, statusCode: nil, detail: nil)
            )
        ]).1)
        XCTAssertNil(snapshot.createdAt, "an unverified head supplies no creation time")
        XCTAssertNil(evaluate(snapshot).blockers.first { $0.kind == .unassignedReview })
        XCTAssertTrue(snapshot.incompleteSources.contains(.timeline))
    }

    /// The soft "waiting for review" item has no blocking flag, so a fallback there reports a wait
    /// measured from creation and nothing goes red. This is the only cell that catches it: the
    /// creation time is known and the timeline is not, so there is no start — not `createdAt`.
    func testAKnownCreationTimeWithAnUnansweredTimelineGivesNoReviewStart() throws {
        let createdAt = t0.addingTimeInterval(-100 * 3_600)
        let snapshot = try XCTUnwrap(map(ready: [
            identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: nil, createdAt: createdAt, isComplete: false,
                reason: MonitorIncompleteReason(kind: .headChanged, statusCode: nil, detail: nil)
            )
        ]).1)
        XCTAssertEqual(snapshot.createdAt, createdAt, "the creation time is a fact about the PR")
        XCTAssertFalse(snapshot.timelineInspected)
        XCTAssertNil(snapshot.reviewStartAt, "an unanswered timeline has no review start")

        let assessment = evaluate(snapshot)
        let awaiting = assessment.blockers.first { $0.kind == .awaitingReview }
        XCTAssertNotNil(awaiting, "the PR still waits for review")
        XCTAssertNil(awaiting?.since, "and the wait is not measured from creation")
        XCTAssertNil(assessment.blockers.first { $0.kind == .unassignedReview })
    }

    private func evaluate(_ snapshot: PRSnapshot) -> BlockerAssessment {
        BlockerEngine.evaluate(
            pr: snapshot,
            rules: BlockerRules(),
            viewer: ViewerContext(login: "me"),
            now: t0,
            calendar: Calendar(identifier: .gregorian)
        )
    }

    /// The review evidence stays complete in every cell above: the Ready answer must not be able to
    /// take the review read down with it, and its failure must not be excused by thin evidence here.
    func testTheReviewEvidenceStaysCompleteWhateverTheReadyAnswerSays() {
        let review = MonitorReview(
            id: "R1", author: "bob", authorNodeID: "U2", state: "APPROVED", body: "lgtm",
            url: nil, submittedAt: t0, commitOID: "sha1"
        )
        for ready in [
            MonitorReadyForReviewCapture(readyForReviewAt: t0, isComplete: true, reason: nil),
            MonitorReadyForReviewCapture(readyForReviewAt: nil, isComplete: true, reason: nil),
            MonitorReadyForReviewCapture(
                readyForReviewAt: nil, isComplete: false,
                reason: MonitorIncompleteReason(kind: .unavailable, statusCode: nil, detail: nil)
            ),
        ] {
            let (_, snapshot) = map(ready: [identifier: ready], reviews: [review])
            XCTAssertEqual(snapshot?.incompleteSources.contains(.reviews), false)
            XCTAssertEqual(snapshot?.latestReviewerStates["bob"]?.state, .approved,
                           "the review evidence is what this cell keeps complete")
        }
    }
}

/// Property-level, not mapping evidence: this asks what the rule does with a state the mapping
/// cannot produce, because "cannot happen" is a claim about today's producers and the rule has to
/// stay safe if one of them changes.
final class PRSnapshotReviewStartTests: XCTestCase {
    /// A recorded event counts even when the flag says the query did not run: the date is an
    /// observation, the flag is about a different read. `BlockerEngineTests` already pinned this
    /// (“known transition time wins”), so the guard here protects the **fallback** only — the
    /// combination below must not swallow a real ready time.
    func testARecordedEventStandsEvenWithoutTheFlag() {
        var snapshot = PRSnapshot()
        let event = Date(timeIntervalSince1970: 1_700_000_000)
        snapshot.readyForReviewAt = event
        snapshot.timelineInspected = false
        snapshot.createdAt = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertEqual(snapshot.reviewStartAt, event)
    }

    /// The fallback, by contrast, does need the flag: a failed read leaves the creation time known
    /// and unusable.
    func testTheFallbackNeedsTheFlag() {
        var snapshot = PRSnapshot()
        snapshot.timelineInspected = false
        snapshot.createdAt = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertNil(snapshot.reviewStartAt)

        snapshot.timelineInspected = true
        XCTAssertEqual(snapshot.reviewStartAt, snapshot.createdAt)
    }

    func testAnInspectedSnapshotPrefersTheEventThenTheCreationTime() {
        var snapshot = PRSnapshot()
        snapshot.timelineInspected = true
        snapshot.createdAt = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertEqual(snapshot.reviewStartAt, snapshot.createdAt, "no event: the creation time is the start")

        let event = Date(timeIntervalSince1970: 1_700_000_000)
        snapshot.readyForReviewAt = event
        XCTAssertEqual(snapshot.reviewStartAt, event, "an event wins over the creation time")
    }
}
