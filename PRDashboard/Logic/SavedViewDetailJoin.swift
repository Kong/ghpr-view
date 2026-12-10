import Foundation

/// Joins the REST Actions jobs Monitor already reads onto the GraphQL rollup entries, for the detail
/// page only.
///
/// The rollup is the authority: every entry appears, and a job that matches none of them is dropped.
/// A job may only add detail to an entry it provably belongs to — same check-run id from the job's
/// `check_run_url`, same head. Anything less and the page would describe one check with another
/// check's data, which reads as a normal answer and is worse than a missing detail.
///
/// Nothing here decides CI health: the engine keeps reading `capture.evaluationChecks`, never this.
enum SavedViewDetailJoin {

    /// One row per rollup entry, in rollup order. No trimming happens here: the wire budget trims
    /// once, so `total` and `truncated` describe what existed rather than what survived.
    ///
    /// `url` is filled from the matched job only when the rollup entry has none: the rollup's own
    /// link is what a reader would expect to follow, and the job's is a fallback, not a correction.
    static func checks(
        rollup: [MonitorCheckRun],
        jobs: [MonitorCheckRun]
    ) -> [SavedViewAPICheck] {
        var jobsByCheckRunID: [Int: MonitorCheckRun] = [:]
        var ambiguous: Set<Int> = []
        for job in jobs {
            // A job without a parseable `check_run_url` has no identity to match on. Skipping it is
            // the only honest option: its `id` is an Actions job id, which is a different number.
            guard let checkRunID = job.databaseID else { continue }
            // A re-run can leave more than one job pointing at the same check run. Letting the last
            // one win would describe this check with another attempt's data and look like a normal
            // answer, so the id is dropped from the lookup entirely: the entry keeps only what the
            // rollup knew, and no reader is told a fact nobody can attribute to one attempt.
            if jobsByCheckRunID.updateValue(job, forKey: checkRunID) != nil {
                ambiguous.insert(checkRunID)
            }
        }
        for checkRunID in ambiguous { jobsByCheckRunID.removeValue(forKey: checkRunID) }

        return rollup.map { entry in
            let job = matchedJob(for: entry, jobsByCheckRunID: jobsByCheckRunID)
            return SavedViewAPICheck(
                name: entry.name,
                status: entry.conclusion ?? entry.status,
                url: entry.url ?? job?.url
            )
        }
    }

    /// Thread rows for the detail page, in the order GitHub returned them, capped by the budget.
    ///
    /// `path` is required on the wire, so a thread GitHub reported without one carries an empty
    /// string: the row is a real thread and dropping it would hide known data over one display
    /// field. It must **not** become a placeholder here — a consumer slicing paths on "/" would read
    /// "(file unknown)" as a real directory. Text surfaces substitute; the data says "no path" by
    /// saying nothing.
    static func threads(_ threads: [MonitorReviewThread]) -> [SavedViewAPIThread] {
        threads.map { thread in
            SavedViewAPIThread(
                path: thread.path ?? "",
                summary: SavedViewAPIDetailBudget.trim(thread.comments.first?.body ?? ""),
                // The collected root comment's URL is this thread's address. Passing it through costs
                // nothing — it was read already — and lets a reader open the thread from the answer.
                url: thread.comments.first?.url
            )
        }
    }

    /// A match needs both identities: the same check-run id *and* the same head. A job read for an
    /// older head describes a check that has since been replaced, and its status is not this PR's.
    private static func matchedJob(
        for entry: MonitorCheckRun,
        jobsByCheckRunID: [Int: MonitorCheckRun]
    ) -> MonitorCheckRun? {
        guard let checkRunID = entry.databaseID, let job = jobsByCheckRunID[checkRunID] else {
            return nil
        }
        guard let entryHead = entry.headOID, !entryHead.isEmpty,
              let jobHead = job.headOID, !jobHead.isEmpty,
              entryHead == jobHead else {
            return nil
        }
        return job
    }
}
