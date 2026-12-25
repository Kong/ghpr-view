import XCTest
@testable import PRDashboard

/// A gate the test opens by hand, so concurrency is deterministic: no sleeps, no relying on
/// the machine being fast enough to keep an order.
actor SavedViewsTestGate {
    private var opened: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func wait(_ key: String) async {
        if opened.contains(key) { return }
        await withCheckedContinuation { continuation in
            waiters[key, default: []].append(continuation)
        }
    }

    func open(_ key: String) {
        guard opened.insert(key).inserted else { return }
        for continuation in waiters.removeValue(forKey: key) ?? [] {
            continuation.resume()
        }
    }
}

actor SavedViewsTestCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// A signal that a loader has reached its wait, so the test can act while the load is in
/// flight instead of guessing with a sleep.
actor SavedViewsTestSignal {
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isSet: Bool { started }

    func signal() {
        started = true
        for continuation in waiters { continuation.resume() }
        waiters.removeAll()
    }

    func wait() async {
        if started { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

extension XCTestCase {
    /// Lets the actors run until the condition holds, and fails the test with a deadline
    /// instead of spinning forever: a test that hangs produces no evidence, and a `while`
    /// loop around `Task.yield()` runs at full CPU with no way out.
    @discardableResult
    func waitUntil(
        _ what: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if await condition() { return true }
            if Date() > deadline {
                XCTFail("timed out after \(timeout)s waiting for \(what)", file: file, line: line)
                return false
            }
            await Task.yield()
        }
    }
}

/// The shared snapshot store: one entry per PR however many views want it, a failure that
/// marks the old values instead of deleting them, and one load per identifier even when two
/// views refresh at the same moment.
final class SavedViewsSnapshotCacheTests: XCTestCase {
    private let reference = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42)
    private var identifier: String { reference.identifier }
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func capture(
        nodeID: String = "PR_42",
        head: String? = "sha1",
        checkID: String = "job-1",
        requiredFailing: Bool = true,
        rollupState: String = "FAILURE",
        failure: MonitorIncompleteReason? = nil
    ) -> MonitorCICapture {
        let check = MonitorCheckRun(
            id: checkID,
            origin: .actionsJob,
            name: "test",
            workflowName: "CI",
            runID: "9",
            runAttempt: 1,
            headOID: head,
            status: "COMPLETED",
            conclusion: requiredFailing ? "FAILURE" : "SUCCESS",
            url: nil,
            startedAt: nil,
            completedAt: nil,
            isRequired: true,
            databaseID: 1
        )
        return MonitorCICapture(
            prNodeID: nodeID,
            headOID: head,
            rollupState: rollupState,
            checks: [check],
            evaluationChecks: [check],
            incompleteReason: failure
        )
    }

    private let httpFailure = MonitorIncompleteReason(kind: .httpError, statusCode: 502, detail: nil)

    func testEntryIsKeyedByStableIdentifier() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture()), identifier: identifier, headOID: "sha1", at: t0)
        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.identifier, "SampleOrg/sampleorg#42", "binding survives a rename because it is the stable id")
        XCTAssertEqual(entry?.headOID, "sha1")
        XCTAssertEqual(entry?.isIncomplete, false)
    }

    /// Two views referencing the same PR share one load. The test holds the load open, so the
    /// second caller is guaranteed to arrive while the first is still reading.
    func testConcurrentRefreshesOfOneIdentifierCollapseIntoOneLoad() async {
        let cache = SavedViewsSnapshotCache()
        let loads = SavedViewsTestCounter()
        let started = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()
        let heads = [identifier: Optional("sha1")]
        let model = self.capture()

        async let first = cache.refresh(identifiers: [identifier], heads: heads, at: t0) { _ in
            await loads.increment()
            await started.signal()
            await gate.wait("load")
            return .complete(model)
        }
        await waitUntil("the first load started") { await started.isSet }
        let second = Task { await cache.refresh(identifiers: [identifier], heads: heads, at: t0) { _ in
            await loads.increment()
            return .complete(self.capture())
        } }
        // Wait for the second view to actually be waiting, so no sleep decides the order.
        await waitUntil("a caller parked on the in-flight load") { await cache.waitingCallers >= 1 }
        await gate.open("load")

        _ = await (first, second.value)
        let count = await loads.value
        XCTAssertEqual(count, 1, "a PR shared by two views is read once")
        let entries = await cache.allEntries()
        XCTAssertEqual(entries.count, 1)
    }

    /// Joining is only allowed for the same revision: a view waiting for another head must
    /// not be handed this one's values.
    func testConcurrentRefreshesForDifferentHeadsDoNotShareAnAnswer() async {
        let cache = SavedViewsSnapshotCache()
        let loads = SavedViewsTestCounter()
        let started = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()

        async let first = cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            await loads.increment()
            await started.signal()
            await gate.wait("first")
            return .complete(self.capture(head: "sha1"))
        }
        await waitUntil("the first load started") { await started.isSet }
        let second = Task { await cache.refresh(identifier: identifier, headOID: "sha2", at: t0.addingTimeInterval(5)) { _ in
            await loads.increment()
            return .complete(self.capture(head: "sha2", requiredFailing: false, rollupState: "SUCCESS"))
        } }
        await waitUntil("a caller parked on the in-flight load") { await cache.waitingCallers >= 1 }
        await gate.open("first")

        let (firstOutcome, secondOutcome) = await (first, second.value)
        let count = await loads.value
        XCTAssertEqual(count, 2, "the second caller loads its own head instead of taking sha1's answer")
        XCTAssertEqual(firstOutcome.headMatch, .matched)
        XCTAssertEqual(secondOutcome.headMatch, .matched, "a view is never told it read a head it did not read")
        XCTAssertEqual(secondOutcome.entry?.headOID, "sha2")
    }

    func testFailureKeepsThePreviousValuesAndMarksThem() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture()), identifier: identifier, headOID: "sha1", at: t0)

        await cache.apply(.failed(httpFailure), identifier: identifier, headOID: nil, at: t0.addingTimeInterval(60))

        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-1"], "the previous values survive a failed refresh")
        XCTAssertEqual(entry?.headOID, "sha1")
        XCTAssertEqual(entry?.lastFailure?.kind, .httpError)
        XCTAssertEqual(entry?.isStale(asOf: t0.addingTimeInterval(61), maxAge: 3600), true, "a failure marks the entry stale")
    }

    /// A PR that was never read keeps no entry: an empty entry would look like "no checks"
    /// rather than "could not be read".
    func testFailureOnAnUnknownIdentifierCreatesNothing() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(
            .failed(MonitorIncompleteReason(kind: .unavailable, statusCode: nil, detail: nil)),
            identifier: identifier,
            headOID: nil,
            at: t0
        )
        let entry = await cache.entry(for: identifier)
        XCTAssertNil(entry)
    }

    func testRefreshThatFailsKeepsTheOldEntryAndMarksIt() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture()), identifier: identifier, headOID: "sha1", at: t0)

        let failure = MonitorIncompleteReason(kind: .unavailable, statusCode: nil, detail: nil)
        let outcome = await cache.refresh(identifier: identifier, headOID: "sha2", at: t0.addingTimeInterval(30)) { _ in
            .failed(failure)
        }

        XCTAssertEqual(outcome.entry?.headOID, "sha1", "a failed refresh does not adopt the new head")
        XCTAssertEqual(outcome.entry?.capture.checks.count, 1)
        XCTAssertEqual(outcome.entry?.lastFailure?.kind, .unavailable)
        XCTAssertNil(outcome.evaluated)
    }

    /// A new head replaces the values; the old revision's checks must not be attributed to it.
    func testNewHeadReplacesTheValues() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture(head: "sha1")), identifier: identifier, headOID: "sha1", at: t0)
        await cache.apply(
            .complete(capture(head: "sha2", checkID: "job-2", requiredFailing: false, rollupState: "SUCCESS")),
            identifier: identifier,
            headOID: "sha2",
            at: t0.addingTimeInterval(120)
        )

        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.headOID, "sha2")
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-2"])
    }

    /// A partial read must not replace a complete snapshot: the worker keeps the numbers they
    /// had, marked stale, and the partial values only serve the evaluation that just ran.
    func testPartialReadDoesNotReplaceACompleteEntry() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture(checkID: "job-complete")), identifier: identifier, headOID: "sha1", at: t0)

        let partial = capture(checkID: "job-partial", failure: httpFailure)
        let outcome = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0.addingTimeInterval(600)) { _ in
            .partial(partial, self.httpFailure)
        }

        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-complete"], "half a read does not overwrite a complete snapshot")
        XCTAssertEqual(entry?.lastFailure?.kind, .httpError, "and the entry is marked in the same write")
        XCTAssertEqual(entry?.isStale(asOf: t0.addingTimeInterval(601), maxAge: 3600), true)
        XCTAssertEqual(outcome.evaluated?.checks.map(\.id), ["job-partial"], "this pass still sees what it confirmed")
    }

    /// The first read for a PR may be partial: it is stored, but labelled as incomplete so it
    /// can never pass for a complete snapshot.
    func testPartialReadOnAnEmptyCacheIsStoredAsIncomplete() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(
            .partial(capture(failure: httpFailure), httpFailure),
            identifier: identifier,
            headOID: "sha1",
            at: t0
        )

        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.isIncomplete, true)
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-1"])
        XCTAssertEqual(entry?.isStale(asOf: t0, maxAge: 3600), true, "a partial snapshot is stale the moment it is stored")
    }

    /// A partial read that confirmed nothing is a failure, not an empty snapshot.
    func testPartialWithNothingConfirmedCreatesNoEntry() async {
        let cache = SavedViewsSnapshotCache()
        let empty = MonitorCICapture(
            prNodeID: "PR_42", headOID: "sha1", rollupState: nil,
            checks: [], evaluationChecks: [], incompleteReason: httpFailure
        )

        await cache.apply(.partial(empty, httpFailure), identifier: identifier, headOID: "sha1", at: t0)

        let entry = await cache.entry(for: identifier)
        XCTAssertNil(entry, "no checks and no rollup is not the same as a PR with no checks")
    }

    /// A read that answers another commit is neither stored nor evaluated, and the caller is
    /// told which case it hit.
    func testReadForAnotherHeadIsNotStoredNorEvaluated() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture(head: "sha1", checkID: "job-1")), identifier: identifier, headOID: "sha1", at: t0)

        let outcome = await cache.refresh(identifier: identifier, headOID: "sha2", at: t0.addingTimeInterval(30)) { _ in
            .complete(self.capture(head: "sha3", checkID: "job-other"))
        }

        XCTAssertEqual(outcome.headMatch, .mismatch(readHead: "sha3"))
        XCTAssertNil(outcome.evaluated, "another commit's checks are not evidence for this one")
        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.headOID, "sha1", "and they never reach the cache")
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-1"])
    }

    /// A failed read reports `unknown`, not a head mismatch: a view shows "unavailable", not
    /// "this data is from an older commit".
    func testFailedReadReportsAnUnknownHead() async {
        let cache = SavedViewsSnapshotCache()

        let outcome = await cache.refresh(identifier: identifier, headOID: "sha2", at: t0) { _ in
            .failed(self.httpFailure)
        }

        XCTAssertEqual(outcome.headMatch, .unknown)
        XCTAssertNil(outcome.entry, "a PR read for the first time keeps no entry")
        XCTAssertEqual(
            outcome.failure?.kind, .httpError,
            "the reason still reaches the caller, or it can only say 'unavailable'"
        )
    }

    /// Two callers waiting for a different head must not each pay for a load: after the first
    /// one starts its read, the second joins it.
    func testTwoWaitersForAnotherHeadShareTheSecondLoad() async {
        let cache = SavedViewsSnapshotCache()
        let loads = SavedViewsTestCounter()
        let started = SavedViewsTestSignal()
        let secondStarted = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()

        async let first = cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            await loads.increment()
            await started.signal()
            await gate.wait("first")
            return .complete(self.capture(head: "sha1"))
        }

        // Both B callers use the same loader: whichever of them starts the second load is the
        // one that signals, so the test never waits for a signal tied to the loser of a race.
        @Sendable func loadSecondHead() async -> SavedViewsMonitorLoad {
            await loads.increment()
            await secondStarted.signal()
            await gate.wait("second")
            return .complete(self.capture(head: "sha2", requiredFailing: false, rollupState: "SUCCESS"))
        }
        async let secondB = cache.refresh(identifier: identifier, headOID: "sha2", at: t0) { _ in
            await loadSecondHead()
        }
        async let thirdB = cache.refresh(identifier: identifier, headOID: "sha2", at: t0) { _ in
            await loadSecondHead()
        }

        // While A holds the load, both B callers are parked on it — nothing else can make the
        // count reach two, so this is the whole waiting population, not a sample of it.
        let bothWaited = await waitUntil("both callers parked on the first load") {
            await cache.waitingCallers == 2
        }
        await gate.open("first")

        if bothWaited {
            // One B started the second load and is gated; the other must have joined it rather
            // than start a read of its own.
            let bStart = await waitUntil("the shared second load started") { await secondStarted.isSet }
            if bStart {
                // At least one caller is parked on the second load. The exact count is not
                // pinned: both waiters may still be unwinding from the first load, and the
                // dedup itself is proven by the load count below.
                _ = await waitUntil("the other caller joined the second load") {
                    await cache.waitingCallers >= 1
                }
            }
        }

        // Opened unconditionally: if a wait above failed, the tasks must still be able to
        // finish, or the test would hang instead of reporting the failure it already recorded.
        await gate.open("second")

        let (_, b2, b3) = await (first, secondB, thirdB)
        let count = await loads.value
        XCTAssertEqual(count, 2, "one load for sha1 and one shared load for sha2")
        XCTAssertEqual(b2.headMatch, .matched)
        XCTAssertEqual(b3.headMatch, .matched)
        XCTAssertEqual(b2.entry?.headOID, "sha2")
    }

    /// An empty partial confirms nothing: with no entry it creates none, and next to a
    /// complete entry it records the failure without touching the values that still stand.
    func testPartialWithNothingConfirmedLeavesACompleteEntryAlone() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(
            .complete(capture(head: "sha1", checkID: "job-1")),
            identifier: identifier,
            headOID: "sha1",
            at: t0
        )
        let empty = MonitorCICapture(
            prNodeID: "PR_42", headOID: "sha1", rollupState: nil,
            checks: [], evaluationChecks: [], incompleteReason: httpFailure
        )

        await cache.apply(.partial(empty, httpFailure), identifier: identifier, headOID: "sha1", at: t0.addingTimeInterval(60))

        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(
            entry?.capture.checks.map(\.id), ["job-1"],
            "a partial that confirmed nothing cannot replace what was confirmed"
        )
        XCTAssertEqual(entry?.lastFailure?.kind, .httpError, "it is still recorded as a failure")
    }

    /// The other half of the pair: a complete read that found no checks concluded that there
    /// are none. Handing back `nil` here would turn a known-empty answer into "could not find
    /// out", and a view shows those two differently.
    func testCompleteReadWithNoChecksIsAConclusionNotAnAbsence() async {
        let cache = SavedViewsSnapshotCache()
        let empty = MonitorCICapture(
            prNodeID: "PR_42", headOID: "sha1", rollupState: nil,
            checks: [], evaluationChecks: [], incompleteReason: nil
        )

        let outcome = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            .complete(empty)
        }

        XCTAssertNotNil(outcome.entry, "a complete read is stored even when it found nothing")
        XCTAssertEqual(outcome.entry?.isIncomplete, false)
        XCTAssertNotNil(outcome.evaluated, "and it is an answer the evaluation can run on")
        XCTAssertEqual(outcome.evaluated?.checks.count, 0)
        XCTAssertNil(outcome.failure, "nothing failed")
        XCTAssertEqual(outcome.entryHeadMatch, .matched)
    }

    /// Through `refresh`, not `apply`: an empty partial must not be handed to the evaluation
    /// that runs now. The write side already refuses to create an entry for it; the read side
    /// used to hand over its empty capture anyway, which reads as "this PR has no checks".
    func testEmptyPartialThroughRefreshIsNeitherStoredNorEvaluated() async {
        let cache = SavedViewsSnapshotCache()
        let empty = MonitorCICapture(
            prNodeID: "PR_42", headOID: "sha1", rollupState: nil,
            checks: [], evaluationChecks: [], incompleteReason: httpFailure
        )

        let outcome = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            .partial(empty, self.httpFailure)
        }

        XCTAssertNil(outcome.entry, "nothing confirmed means no entry")
        XCTAssertNil(outcome.evaluated, "and nothing for the evaluation to run on")
        XCTAssertEqual(outcome.failure?.kind, .httpError, "the reason still reaches the caller")
        XCTAssertNil(outcome.entryHeadMatch, "there is no entry to judge")
    }

    /// A read that loses its race to a newer write is diagnostics only: the entry is the newer
    /// one, and an old failure must not be reported as the current state.
    func testASupersededFailureDoesNotBecomeTheCurrentState() async {
        let cache = SavedViewsSnapshotCache()
        let started = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()

        async let slow = cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            await started.signal()
            await gate.wait("slow")
            return .failed(self.httpFailure)
        }
        await waitUntil("the slow read started") { await started.isSet }
        // A newer write for the same identifier lands while the slow read is still out.
        await cache.apply(
            .complete(capture(head: "sha1", checkID: "job-new")),
            identifier: identifier,
            headOID: "sha1",
            at: t0.addingTimeInterval(1)
        )
        await gate.open("slow")

        let outcome = await slow
        XCTAssertTrue(outcome.superseded, "the slow read lost its race")
        XCTAssertEqual(outcome.entry?.capture.checks.map(\.id), ["job-new"], "the newer values stand")
        XCTAssertNil(outcome.evaluated, "a thrown-away read evaluates nothing")
        XCTAssertEqual(outcome.failure?.kind, .httpError, "its reason stays as diagnostics")
        XCTAssertEqual(outcome.entryHeadMatch, .matched, "and the entry really does answer the head that was asked for")
    }

    /// A partial read for one head keeps an existing complete entry for another. The entry is
    /// still the old head's, so a caller that renders it as this read's answer would be wrong.
    func testAKeptEntryForAnotherHeadIsReportedAsSuch() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(
            .complete(capture(head: "shaA", checkID: "job-a")),
            identifier: identifier,
            headOID: "shaA",
            at: t0
        )

        let partialB = capture(head: "shaB", checkID: "job-b", failure: httpFailure)
        let outcome = await cache.refresh(identifier: identifier, headOID: "shaB", at: t0.addingTimeInterval(30)) { _ in
            .partial(partialB, self.httpFailure)
        }

        XCTAssertEqual(outcome.headMatch, .matched, "this read did answer the head that was asked for")
        XCTAssertEqual(outcome.entry?.headOID, "shaA", "but the kept complete entry belongs to the other head")
        XCTAssertEqual(outcome.entryHeadMatch, .mismatch(readHead: "shaA"))
        XCTAssertEqual(outcome.evaluated?.checks.map(\.id), ["job-b"], "the evaluation uses this read's own values")
    }

    /// Two different failures on a cache that holds nothing: no entry, no values to evaluate,
    /// and a reason the caller can actually tell apart. Without the reason, a PR that was
    /// never read looks the same whether it was rate limited or forbidden.
    func testEmptyCacheFailuresStayDistinguishable() async {
        let cache = SavedViewsSnapshotCache()
        let rateLimited = MonitorIncompleteReason(kind: .rateLimited, statusCode: 403, detail: "budget exhausted")

        let http = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            .failed(self.httpFailure)
        }
        let limited = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            .failed(rateLimited)
        }

        for outcome in [http, limited] {
            XCTAssertNil(outcome.entry, "a PR that never read successfully keeps no entry")
            XCTAssertNil(outcome.evaluated, "and there is nothing to evaluate")
            XCTAssertEqual(outcome.headMatch, SavedViewsHeadMatch.unknown)
        }
        XCTAssertEqual(http.failure?.kind, .httpError)
        XCTAssertEqual(limited.failure?.kind, .rateLimited)
        XCTAssertNotEqual(http.failure?.kind, limited.failure?.kind, "the two reasons are told apart")
    }

    /// A caller that arrives after the load finished starts a new read. The finished task
    /// left the in-flight table before its value resolved, so nobody joins a promise that
    /// nobody is going to clear.
    func testARequestArrivingAfterTheLoadFinishedStartsANewOne() async {
        let cache = SavedViewsSnapshotCache()
        let loads = SavedViewsTestCounter()

        for _ in 0..<2 {
            _ = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
                await loads.increment()
                return .complete(self.capture(head: "sha1"))
            }
        }

        let count = await loads.value
        XCTAssertEqual(count, 2, "a finished load is not reused for a request that comes after it")
    }

    /// A load that answers after its identifier was pruned must not bring the entry back.
    func testLateReturnAfterPruneDoesNotResurrectTheEntry() async {
        let cache = SavedViewsSnapshotCache()
        let started = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()

        async let refresh = cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            await started.signal()
            await gate.wait("load")
            return .complete(self.capture())
        }
        await waitUntil("the first load started") { await started.isSet }
        await cache.prune(keeping: [])
        await gate.open("load")

        let outcome = await refresh
        XCTAssertEqual(outcome.superseded, true)
        let entry = await cache.entry(for: identifier)
        XCTAssertNil(entry, "a pruned PR stays gone even when its read lands later")
    }

    func testLateReturnAfterRemoveAllDoesNotResurrectTheEntry() async {
        let cache = SavedViewsSnapshotCache()
        let started = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()

        async let refresh = cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            await started.signal()
            await gate.wait("load")
            return .complete(self.capture())
        }
        await waitUntil("the first load started") { await started.isSet }
        await cache.removeAll()
        await gate.open("load")

        _ = await refresh
        let entry = await cache.entry(for: identifier)
        XCTAssertNil(entry)
    }

    /// Newer values that land while an older load is in flight win, whatever order the reads
    /// finish in.
    func testAnOlderLoadDoesNotOverwriteNewerValues() async {
        let cache = SavedViewsSnapshotCache()
        let started = SavedViewsTestSignal()
        let gate = SavedViewsTestGate()

        async let slow = cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            await started.signal()
            await gate.wait("load")
            return .complete(self.capture(head: "sha1", checkID: "job-old"))
        }
        await waitUntil("the first load started") { await started.isSet }
        await cache.apply(
            .complete(capture(head: "sha2", checkID: "job-new", requiredFailing: false, rollupState: "SUCCESS")),
            identifier: identifier,
            headOID: "sha2",
            at: t0.addingTimeInterval(90)
        )
        await gate.open("load")

        let outcome = await slow
        XCTAssertEqual(outcome.superseded, true)
        let entry = await cache.entry(for: identifier)
        XCTAssertEqual(entry?.headOID, "sha2")
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-new"], "the newer revision survives the late read")
    }
}

/// Applying acquisition results: what a view sees after a good pass, a partial pass and a
/// pass that confirmed nothing.
@MainActor
final class SavedViewsSnapshotCoordinatorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let reference = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42)
    private var identifier: String { reference.identifier }

    private func capture(
        nodeID: String = "PR_42",
        head: String? = "sha1",
        checkID: String = "job-1",
        incomplete: MonitorIncompleteReason? = nil,
        keepValues: Bool = true,
        rollupState: String? = "FAILURE"
    ) -> MonitorCICapture {
        let check = MonitorCheckRun(
            id: checkID, origin: .actionsJob, name: "test", workflowName: "CI",
            runID: "9", runAttempt: 1, headOID: head, status: "COMPLETED",
            conclusion: "FAILURE", url: nil, startedAt: nil, completedAt: nil,
            isRequired: true, databaseID: 1
        )
        return MonitorCICapture(
            prNodeID: nodeID,
            headOID: head,
            rollupState: rollupState,
            checks: keepValues ? [check] : [],
            evaluationChecks: keepValues ? [check] : [],
            incompleteReason: incomplete,
            requirednessUnavailable: false
        )
    }

    func testCompletePassRefreshesTheEntry() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [capture()],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.refreshed, [identifier])
        XCTAssertTrue(summary.failed.isEmpty)
        XCTAssertEqual(summary.ciUntrusted, [], "a clean read of the expected head leaves CI trustworthy")
        XCTAssertTrue(summary.noConclusion.isEmpty)
        let entry = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(entry?.capture.checks.count, 1)
        XCTAssertEqual(entry?.isIncomplete, false)
        let stale = await coordinator.isStale(identifier, asOf: t0.addingTimeInterval(10))
        XCTAssertEqual(stale, false)
    }

    /// A degraded capture still carries what it confirmed, so it is handed to this pass's
    /// evaluation *and* the stored entry is marked stale.
    func testDegradedCaptureStoresItsValuesAndMarksTheEntry() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [capture(incomplete: MonitorIncompleteReason(kind: .rateLimited, statusCode: nil, detail: nil))],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        // No complete snapshot existed, so this pass stored the values as incomplete rather
        // than keeping older ones.
        XCTAssertEqual(summary.degraded, [])
        XCTAssertEqual(summary.failed[identifier]?.kind, .rateLimited)
        XCTAssertEqual(summary.evaluated[identifier]?.checks.map(\.id), ["job-1"])
        let entry = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(entry?.isIncomplete, true, "a first partial read is stored but never as complete")
        let stale = await coordinator.isStale(identifier, asOf: t0.addingTimeInterval(10))
        XCTAssertEqual(stale, true)
    }

    /// The coordinator is the layer that hands values to the evaluation, so the distinction
    /// has to hold here too: a pass that confirmed nothing gives it nothing.
    func testAPassThatConfirmedNothingIsNotHandedToTheEvaluation() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [capture(
                incomplete: MonitorIncompleteReason(kind: .httpError, statusCode: 502, detail: nil),
                keepValues: false,
                rollupState: nil
            )],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        XCTAssertNil(summary.evaluated[identifier], "nothing was confirmed, so there is nothing to evaluate")
        XCTAssertEqual(summary.failed[identifier]?.kind, .httpError, "and the caller still learns why")
        XCTAssertEqual(summary.degraded, [], "an empty read is not progress to degrade from")
    }

    /// A read can be rate limited and downgraded at once. Both signals have to survive: the
    /// shortfall stays a failure, and the requiredness is still reported as unknown.
    func testRateLimitAndUnknownRequirednessKeepBothSignals() async {
        let rateLimited = MonitorIncompleteReason(kind: .rateLimited, statusCode: 429, detail: "secondary limit")
        var values = capture()
        values.incompleteReason = rateLimited
        values.requirednessUnavailable = true

        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [values],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.failed[identifier]?.kind, .rateLimited, "the read did come up short")
        XCTAssertEqual(
            summary.evaluated[identifier]?.requirednessDiagnostic?.kind, .requirednessUnavailable,
            "and requiredness is still reported as unknown, not dropped because a rate limit was there"
        )
        XCTAssertEqual(summary.evaluated[identifier]?.requirednessDiagnostic?.detail, "secondary limit")
        XCTAssertEqual(summary.ciUntrusted, [identifier])
    }

    /// A capture that does not name its revision is a third answer: not evaluated, recorded
    /// as unknown, and — when the caller asked for a revision — not written as that one.
    /// A mixed batch keeps all three outcomes apart and leaves prior entries alone.
    func testAMixedBatchKeepsMatchedRejectedAndHeadlessCapturesApart() async {
        let cache = SavedViewsSnapshotCache()
        let coordinator = SavedViewsSnapshotCoordinator(cache: cache)
        let other = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
        let headless = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 44)
        // Prior values exist for all three PRs, so "not overwritten" is observable.
        await coordinator.apply(
            captures: [capture(), capture(nodeID: "PR_43"), capture(nodeID: "PR_44")],
            references: ["PR_42": reference, "PR_43": other, "PR_44": headless],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1", "SampleOrg/sampleorg#44": "sha1"],
            at: t0
        )

        let summary = await coordinator.apply(
            captures: [
                capture(checkID: "job-new"),
                capture(nodeID: "PR_43", head: "shaOther", checkID: "job-other"),
                capture(nodeID: "PR_44", head: nil, checkID: "job-headless"),
            ],
            references: ["PR_42": reference, "PR_43": other, "PR_44": headless],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1", "SampleOrg/sampleorg#44": "sha1"],
            at: t0.addingTimeInterval(60)
        )

        XCTAssertEqual(summary.evaluated.keys.sorted(), [identifier], "only the matching capture is evidence")
        XCTAssertEqual(summary.headRejected[other.identifier], .mismatch(readHead: "shaOther"))
        XCTAssertEqual(summary.headRejected[headless.identifier], .unknown)
        XCTAssertEqual(summary.noConclusion, [other.identifier, headless.identifier])
        let kept43 = await coordinator.entries(for: [other.identifier]).first
        XCTAssertEqual(kept43?.capture.checks.map(\.id), ["job-1"], "rejected capture did not overwrite")
        let kept44 = await coordinator.entries(for: [headless.identifier]).first
        XCTAssertEqual(kept44?.capture.checks.map(\.id), ["job-1"], "the headless capture was not written as this head")
        XCTAssertEqual(kept44?.headOID, "sha1", "and the stored entry still says which revision it describes")
        let refreshed = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(refreshed?.capture.checks.map(\.id), ["job-new"], "the matching capture did update")
    }

    /// A headless read must not hide what is already known: the entry handed back can be an
    /// older one whose revision is known, and the caller needs that fact, not `.unknown`.
    func testAHeadlessRefreshStillReportsTheKnownHeadOfTheEntryItReturns() async {
        let cache = SavedViewsSnapshotCache()
        await cache.apply(.complete(capture()), identifier: identifier, headOID: "sha1", at: t0)

        var headless = capture(checkID: "job-headless")
        headless.headOID = nil
        let outcome = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0.addingTimeInterval(30)) { _ in
            .complete(headless)
        }

        XCTAssertEqual(outcome.headMatch, .unknown, "this read did not name its revision")
        XCTAssertEqual(outcome.entryHeadMatch, .matched, "but the entry it hands back does")
        XCTAssertEqual(outcome.entry?.capture.checks.map(\.id), ["job-1"], "and the old values are untouched")
        XCTAssertNil(outcome.evaluated)
    }

    /// The single-identifier path needs the same guard: a capture that names no revision must
    /// not be evaluated against the head the caller asked for.
    func testASingleRefreshRejectsACaptureThatNamesNoHead() async {
        let cache = SavedViewsSnapshotCache()
        var headless = capture()
        headless.headOID = nil

        let outcome = await cache.refresh(identifier: identifier, headOID: "sha1", at: t0) { _ in
            .complete(headless)
        }

        XCTAssertNil(outcome.evaluated, "values whose revision is unknown are not evidence")
        // No entry came back, so there is no head to report: `.unknown` here would claim an
        // entry exists whose revision is unknown, which is a different (and false) statement.
        XCTAssertNil(outcome.entryHeadMatch)
        let stored = await cache.entry(for: identifier)
        XCTAssertNil(stored, "and they are not stored under the head the caller asked for")
    }

    /// The batch path is where the head check used to be unreachable: it passed each
    /// capture's own head as the expectation, so the comparison was a value against itself.
    /// One capture from another revision must be dropped from both the cache and the
    /// evaluation, and the drop must be visible.
    func testABatchCaptureForAnotherHeadIsNeitherStoredNorEvaluated() async {
        let other = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [capture(head: "shaOther", checkID: "job-stale"), capture(nodeID: "PR_43")],
            references: ["PR_42": reference, "PR_43": other],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.headRejected[identifier], .mismatch(readHead: "shaOther"), "the drop is recorded")
        XCTAssertNil(summary.evaluated[identifier], "another revision's values are not evaluated")
        XCTAssertFalse(summary.refreshed.contains(identifier), "and nothing was written for it")
        let stored = await coordinator.entries(for: [identifier]).first
        XCTAssertNil(stored, "nothing was stored for the rejected head")
        XCTAssertEqual(summary.refreshed, [other.identifier], "the other PR is unaffected")
    }

    /// The engine's input is per PR and comes from the capture that was evaluated, not from
    /// the cache's buckets: one PR without evidence must not mark another PR's CI untrusted,
    /// and a PR whose values were kept by the cache is not "no conclusion".
    func testCITrustworthinessIsDecidedPerPRFromTheEvaluatedCapture() async {
        let other = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
        let untrustedReason = MonitorIncompleteReason(
            kind: .requirednessUnavailable, statusCode: nil, detail: "rollup rejected isRequired"
        )
        var untrusted = capture()
        untrusted.incompleteReason = untrustedReason
        untrusted.requirednessUnavailable = true
        let clean = capture(nodeID: "PR_43")

        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [untrusted, clean],
            references: ["PR_42": reference, "PR_43": other],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.ciUntrusted, [identifier], "only the PR whose requiredness is unknown")
        XCTAssertFalse(summary.ciUntrusted.contains(other.identifier), "the other PR's CI is fine")
        XCTAssertTrue(summary.noConclusion.isEmpty, "both PRs produced a conclusion this pass")
    }

    /// A pass that reached no conclusion for one PR says so for that PR only.
    func testAPassWithNoConclusionForAPRDoesNotAffectItsNeighbours() async {
        let other = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [
                capture(
                    incomplete: MonitorIncompleteReason(kind: .httpError, statusCode: 502, detail: nil),
                    keepValues: false,
                    rollupState: nil
                ),
                capture(nodeID: "PR_43"),
            ],
            references: ["PR_42": reference, "PR_43": other],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.noConclusion, [identifier], "this PR got no answer")
        XCTAssertEqual(summary.ciUntrusted, [], "and no conclusion is not the same as an untrusted one")
        XCTAssertEqual(summary.evaluated.keys.sorted(), [other.identifier])
        XCTAssertEqual(summary.refreshed, [other.identifier])
    }

    /// An empty partial over an existing complete entry keeps the old values for display, and
    /// still has to be reported as "no conclusion this round" — otherwise the upper layer
    /// reads a degraded pass as a checked one.
    func testADegradedPassOverACompleteEntryStillCountsAsNoConclusion() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        await coordinator.apply(
            captures: [capture()],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        let summary = await coordinator.apply(
            captures: [capture(
                incomplete: MonitorIncompleteReason(kind: .httpError, statusCode: 502, detail: nil),
                keepValues: false,
                rollupState: nil
            )],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0.addingTimeInterval(30)
        )

        XCTAssertEqual(summary.degraded, [identifier])
        XCTAssertNil(summary.evaluated[identifier])
        XCTAssertEqual(summary.noConclusion, [identifier], "this pass concluded nothing, and says so")
        let entry = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(entry?.capture.checks.map(\.id), ["job-1"], "the old same-head values are kept for display")
        XCTAssertEqual(entry?.headOID, "sha1")
    }

    /// A read whose values are all present but whose requiredness is unknown is not a partial
    /// read: judging it by its reason marked the entry stale forever, for a fact that says
    /// nothing about the numbers. The diagnostic still travels with the entry for the engine.
    func testARequirednessOnlyDiagnosticLeavesTheEntryFresh() async {
        let reason = MonitorIncompleteReason(
            kind: .requirednessUnavailable, statusCode: nil, detail: "rollup rejected isRequired"
        )
        var values = capture()
        values.incompleteReason = reason
        values.requirednessUnavailable = true

        XCTAssertEqual(
            SavedViewsMonitorLoad(capture: values, failure: reason), .complete(values),
            "a diagnostic is not a shortfall"
        )

        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [values],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.refreshed, [identifier])
        XCTAssertTrue(summary.failed.isEmpty, "the read did not come up short")
        XCTAssertEqual(summary.evaluated[identifier]?.checks.count, 1)
        let entry = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(entry?.isIncomplete, false)
        XCTAssertEqual(
            entry?.capture.requirednessDiagnostic?.kind, .requirednessUnavailable,
            "but the diagnostic travels with the entry"
        )
        let stale = await coordinator.isStale(identifier, asOf: t0.addingTimeInterval(10))
        XCTAssertEqual(stale, false, "a fact about requiredness does not make the numbers old")
        XCTAssertTrue(values.ciUntrusted, "and the engine's test still sees it")
    }

    /// The other half: a complete pass that found no checks concluded there are none, and that
    /// answer has to reach the evaluation. `nil` here would render as "data unavailable".
    func testACompletePassWithNoChecksReachesTheEvaluationAsAnAnswer() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [capture(keepValues: false)],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.refreshed, [identifier])
        XCTAssertNotNil(summary.evaluated[identifier], "a known-empty answer is still an answer")
        XCTAssertEqual(summary.evaluated[identifier]?.checks.count, 0)
        XCTAssertTrue(summary.failed.isEmpty)
        let entry = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(entry?.isIncomplete, false)
    }

    /// A later partial pass must leave an existing complete snapshot alone.
    func testDegradedCaptureDoesNotOverwriteACompleteEntry() async {
        let cache = SavedViewsSnapshotCache()
        let coordinator = SavedViewsSnapshotCoordinator(cache: cache)
        await coordinator.apply(
            captures: [capture()],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0
        )

        let summary = await coordinator.apply(
            captures: [capture(incomplete: MonitorIncompleteReason(kind: .httpError, statusCode: 502, detail: nil))],
            references: ["PR_42": reference],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1"],
            at: t0.addingTimeInterval(60)
        )

        XCTAssertEqual(summary.degraded, [identifier])
        let entry = await coordinator.entries(for: [identifier]).first
        XCTAssertEqual(entry?.isIncomplete, false, "the complete snapshot stays complete")
        XCTAssertEqual(entry?.lastFailure?.kind, .httpError)
        XCTAssertEqual(entry?.capturedAt, t0, "and it keeps the date of the data it holds")
    }

    /// Identifiers without a reference cannot be addressed by a view and are ignored.
    func testCaptureWithoutAReferenceIsIgnored() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [capture(nodeID: "PR_UNKNOWN")],
            references: [:],
            expectedHeads: [:],
            at: t0
        )
        XCTAssertTrue(summary.refreshed.isEmpty)
        let entries = await coordinator.entries(for: ["SampleOrg/sampleorg#42"])
        XCTAssertTrue(entries.isEmpty)
    }

    /// A view shows only its own members, in its own order, and never invents an entry.
    func testEntriesFollowViewMembership() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let other = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
        await coordinator.apply(
            captures: [capture(), capture(nodeID: "PR_43")],
            references: ["PR_42": reference, "PR_43": other],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1"],
            at: t0
        )

        let onlySecond = await coordinator.entries(for: [other.identifier])
        XCTAssertEqual(onlySecond.map(\.identifier), [other.identifier])

        let unknown = await coordinator.entries(for: ["SampleOrg/sampleorg#999"])
        XCTAssertTrue(unknown.isEmpty, "an unread PR is not a PR with no checks")
    }

    func testPruneKeepsTheUnionOfEveryView() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let other = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
        await coordinator.apply(
            captures: [capture(), capture(nodeID: "PR_43")],
            references: ["PR_42": reference, "PR_43": other],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1"],
            at: t0
        )

        await coordinator.prune(keeping: [other.identifier])

        let remaining = await coordinator.entries(for: [identifier, other.identifier])
        XCTAssertEqual(remaining.map(\.identifier), [other.identifier])
    }
}

/// `.ci` reaches the engine per PR, from the pass that produced the values. The three cases
/// below are the whole rule; the middle one is the one a summary bucket would have got wrong.
@MainActor
final class SavedViewsCITrustTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let degraded = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 42)
    private let clean = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43)
    private let neverReached = PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 44)

    private func capture(nodeID: String, head: String, checks: Bool, incomplete: MonitorIncompleteReason?) -> MonitorCICapture {
        let check = MonitorCheckRun(
            id: "job-\(nodeID)", origin: .actionsJob, name: "test", workflowName: "CI",
            runID: "9", runAttempt: 1, headOID: head, status: "COMPLETED",
            conclusion: "FAILURE", url: nil, startedAt: nil, completedAt: nil,
            isRequired: true, databaseID: 1
        )
        return MonitorCICapture(
            prNodeID: nodeID, headOID: head, rollupState: checks ? "FAILURE" : nil,
            checks: checks ? [check] : [], evaluationChecks: checks ? [check] : [],
            incompleteReason: incomplete, requirednessUnavailable: false
        )
    }

    func testCITruthIsDecidedPerPRAndAbsenceIsNotAConclusion() async {
        let coordinator = SavedViewsSnapshotCoordinator()
        let summary = await coordinator.apply(
            captures: [
                capture(nodeID: "PR_42", head: "sha1", checks: true,
                        incomplete: MonitorIncompleteReason(kind: .rateLimited, statusCode: 429, detail: "slow down")),
                // A trusted read that found no checks: "no CI", not "unknown".
                capture(nodeID: "PR_43", head: "sha1", checks: false, incomplete: nil),
            ],
            references: ["PR_42": degraded, "PR_43": clean],
            expectedHeads: ["SampleOrg/sampleorg#42": "sha1", "SampleOrg/sampleorg#43": "sha1"],
            at: t0
        )

        XCTAssertEqual(summary.ciUntrusted, ["SampleOrg/sampleorg#42"], "only the read that failed its own requirement")

        var degradedSnapshot = PRSnapshot()
        degradedSnapshot.incompleteSources = []
        let marked = summary.snapshotWithCITruth(degradedSnapshot, identifier: "SampleOrg/sampleorg#42")
        XCTAssertTrue(marked.incompleteSources.contains(.ci), "this PR's CI is not trustworthy")

        var cleanSnapshot = PRSnapshot()
        cleanSnapshot.incompleteSources = []
        let unmarked = summary.snapshotWithCITruth(cleanSnapshot, identifier: "SampleOrg/sampleorg#43")
        XCTAssertFalse(unmarked.incompleteSources.contains(.ci),
                       "no checks is a conclusion, not a gap — marking it would say 'unknown'")

        var otherSources = PRSnapshot()
        otherSources.incompleteSources = [.reviewThreads]
        let untouched = summary.snapshotWithCITruth(otherSources, identifier: "SampleOrg/sampleorg#44")
        XCTAssertTrue(untouched.incompleteSources.contains(.ci), "a PR this pass never reached is not 'no CI'")
        XCTAssertTrue(untouched.incompleteSources.contains(.reviewThreads), "and other sources keep their own truth")
    }
}
