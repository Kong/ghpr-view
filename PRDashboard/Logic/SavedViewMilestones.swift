import Foundation

// MARK: - Saved Views · milestone counters as #18 collects them
//
// Contract: `#ghpr:604cdbe5`. Three rules, each because the alternative answers with something
// plausible instead of something true:
//
// * **Counts come from GitHub's `totalCount`, never from a list of nodes.** A milestone's
//   pull-request connections are read with `first: N`, so counting what came back would shrink the
//   denominator as the list truncates and inflate progress. `MilestoneSummary` already obeys this;
//   this file only carries those numbers across, and nothing here may re-derive them.
// * **An unread count stays absent, not zero.** The wire's `progress` is a dictionary of the views
//   that have a reading; a missing entry means "not collected", which the service reports as
//   unavailable. A zero-filled entry would render as 0% and look like a real answer.
// * **Collection is a separate pass from evaluation.** The evaluation closure is synchronous — it
//   answers a request from what is already known. Fetching inside it would either block the request
//   or, worse, invite a default that reads as a count.
//
// What this does not do, deliberately: resolve a milestone view's `title` to a number. The binding
// carries `number` because a title can be renamed; a title-only view therefore reports unknown
// counters rather than being guessed at by a second query with its own failure modes.

/// The milestone titles a snapshot has actually read, offered as quick input for the milestone
/// editor.
///
/// These are suggestions, not a list of the repository's milestones: a title appears only if a
/// collected pull request carried it. Two consequences worth keeping in mind when reading the
/// result — the pool holds only what this round collected (the merged section is the last 24
/// hours), and a milestone no collected pull request carries cannot be offered.
///
/// Only rows whose collection *answered* the question are candidates (`milestoneKnown == true`).
/// An unanswered row may still carry a title kept purely for display, and offering that would put
/// a title in front of someone that may no longer exist in the repository.
enum MilestoneSuggestions {
    /// Titles seen in one repository's collected pull requests, de-duplicated case-insensitively
    /// (the way filtering compares them) and sorted case-insensitively so the order is stable.
    static func titles(in snapshot: LocalSnapshot, repository: String) -> [String] {
        let wanted = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return [] }
        let rows = snapshot.pullRequests.authored
            + snapshot.pullRequests.reviewRequests
            + snapshot.pullRequests.mentioned
            + snapshot.pullRequests.directMentions
            + snapshot.pullRequests.mergedLast24h
        var seen = Set<String>()
        var titles: [String] = []
        for row in rows {
            guard row.repository.compare(wanted, options: .caseInsensitive) == .orderedSame,
                  row.milestoneKnown == true,
                  let title = row.milestoneTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { continue }
            guard seen.insert(title.lowercased()).inserted else { continue }
            titles.append(title)
        }
        return titles.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

/// Maps one collected summary onto the wire shape a milestone view reports.
///
/// `closedUnmergedCount` is carried but stays outside the denominator: a milestone does not become
/// closer to done because somebody closed a PR without merging it.
extension SavedViewMilestoneProgress {
    init(summary: MilestoneSummary) {
        self.init(
            repository: summary.repoFullName,
            title: summary.title,
            dueOn: summary.dueOn,
            // Kept so the aggregate can tell a milestone that was read as closed from one whose
            // state was never read. Dropping it here is how a closed milestone keeps a section.
            state: summary.state,
            mergedCount: summary.mergedCount,
            openCount: summary.openCount,
            closedUnmergedCount: summary.closedUnmergedCount,
            fetchedAt: summary.fetchedAt
        )
    }
}

/// Reads one milestone's counters. Injected rather than owned, so tests never reach the network and
/// the app passes its GitHub client.
typealias SavedViewMilestoneFetch = @Sendable (_ repo: String, _ number: Int) async throws -> MilestoneSummary

/// The counters the app has actually read, keyed by the milestone itself — `owner/repo#number`.
///
/// Keyed by the milestone rather than by the view because a view's binding can change: keeping one
/// entry per view id would hand a renamed or renumbered view its old counts, and the freshness rule
/// would then delay reading the new binding. Two views bound to the same milestone share one read,
/// which is the same fact, not a shortcut.
@MainActor
final class SavedViewMilestoneCache {
    struct Entry: Equatable {
        var progress: SavedViewMilestoneProgress
        var fetchedAt: Date
    }

    private(set) var entries: [String: Entry] = [:]

    init() {}

    /// How long a reading is used before another fetch is attempted: a throttle, not a judgement.
    /// Shortening it makes the app read GitHub more often and changes nothing about what is shown.
    static let maxAge: TimeInterval = 15 * 60

    /// When a reading is old enough to be labelled as old in the output.
    ///
    /// Kept separate from `maxAge` on purpose, even while they hold the same number: one paces
    /// fetching, the other decides what the reader is told. Sharing a single constant would mean
    /// that tuning the refresh interval silently rewrites the terminal output — noisy when the
    /// interval shrinks, silent about genuinely old numbers when it grows.
    static let staleAfter: TimeInterval = 15 * 60

    /// Whether a reading should be labelled as old, as the wire carries it: `nil` when the reading
    /// time is unknown, because "unknown" and "not old" are different answers.
    ///
    /// The comparison uses the response's own `generatedAt` — when this answer was built — so the
    /// label never depends on a second clock.
    nonisolated static func staleness(fetchedAt: Date?, answeredAt: Date) -> Bool? {
        guard let fetchedAt else { return nil }
        return answeredAt.timeIntervalSince(fetchedAt) >= staleAfter
    }

    /// `owner/repo#number`, or nil when the definition does not name both.
    static func key(for definition: SavedViewDefinition) -> String? {
        guard definition.kind == .milestone,
              let binding = definition.source.milestone,
              let number = binding.number else { return nil }
        let parts = binding.repo.split(separator: "/")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return "\(parts[0])/\(parts[1])#\(number)"
    }

    func store(_ progress: SavedViewMilestoneProgress, key: String, at date: Date) {
        entries[key] = Entry(progress: progress, fetchedAt: date)
    }

    /// The readings keyed by the milestone itself — `owner/repo#number`.
    ///
    /// The aggregate groups many milestones, so it needs the cache's own keys. `progress(for:)` answers
    /// per view id, which cannot say which milestone a reading belongs to once two views share one.
    func progressByMilestoneKey() -> [String: SavedViewMilestoneProgress] {
        entries.mapValues(\.progress)
    }

    /// The readings for these views, as the wire takes them: only views that have one.
    ///
    /// Looked up through the definition's *current* binding, so a view that was pointed at another
    /// milestone reports nothing until that milestone has been read — its previous numbers belonged
    /// to a different milestone and are not an answer about this one.
    func progress(for definitions: [SavedViewDefinition], now: Date = Date()) -> [String: SavedViewMilestoneProgress] {
        var result: [String: SavedViewMilestoneProgress] = [:]
        for definition in definitions {
            guard let key = Self.key(for: definition), let entry = entries[key] else { continue }
            result[definition.id] = entry.progress
        }
        return result
    }

    /// When each view's counters were read, so an old reading can say it is old.
    func fetchedAt(for definitions: [SavedViewDefinition]) -> [String: Date] {
        var result: [String: Date] = [:]
        for definition in definitions {
            guard let key = Self.key(for: definition), let entry = entries[key] else { continue }
            result[definition.id] = entry.fetchedAt
        }
        return result
    }

    /// Views whose counters are worth (re-)reading now: never read, or read for a different binding,
    /// or older than `maxAge`.
    func definitionsNeedingRefresh(
        _ definitions: [SavedViewDefinition],
        now: Date = Date(),
        maxAge: TimeInterval = SavedViewMilestoneCache.maxAge
    ) -> [SavedViewDefinition] {
        definitions.filter { definition in
            guard let key = Self.key(for: definition) else { return false }
            guard let entry = entries[key] else { return true }
            return now.timeIntervalSince(entry.fetchedAt) >= maxAge
        }
    }
}

extension SavedViewDefinition {
    /// A milestone view this build can read: the binding names a repository **and** a number.
    var isFetchableMilestone: Bool {
        guard let binding = source.milestone, binding.number != nil else { return false }
        return binding.repo.split(separator: "/").count == 2
    }
}

@MainActor
extension SavedViewsRuntime {
    /// The milestone cache as `owner/repo#number` keys — the shape the aggregate takes.
    ///
    /// `progress(for:)` answers per view id, which is right for a single milestone view and wrong for
    /// the aggregate: it groups many milestones, and a view id says nothing about which milestone a
    /// reading belongs to. The cache is already keyed by the milestone itself, so the aggregate reads
    /// those keys directly rather than re-deriving them from bindings.
    func milestoneProgressByMilestoneKey() -> [String: SavedViewMilestoneProgress] {
        milestoneCache.progressByMilestoneKey()
    }

    /// The `builtin-milestones` sections from what this build already holds.
    ///
    /// - Parameters:
    ///   - profile: the active profile; its `.milestone` views are the tracked bindings.
    ///   - snapshot: the local cache the panel already renders.
    ///   - profileViewRows: rows the caller proved are fresh local hits of the profile's own views.
    ///     Only fresh hits belong here: a stale hit would put a pull request under a milestone it has
    ///     since left.
    ///   - observationRound: the collection round of an observation, when the caller counts rounds,
    ///     used only to break `updatedAt` ties.
    ///   - isBlocked: this round's blocking judgement, from the existing engine's output.
    ///
    /// Nothing here reads the network: rows come from the cache and counters from readings the app
    /// has already made.
    func milestoneSections(
        profile: Profile?,
        snapshot: LocalSnapshot?,
        profileViewRows: [LocalPRSnapshot] = [],
        evaluations: [String: SavedViewEvaluationInput] = [:],
        observationRound: (LocalPRSnapshot) -> Int? = { _ in nil },
        isBlocked: (LocalPRSnapshot) -> Bool = { _ in false }
    ) -> MilestoneSections.Result {
        let tracked = (profile?.views ?? []).compactMap { view -> MilestoneSections.TrackedMilestone? in
            guard view.kind == .milestone, let binding = view.source.milestone else { return nil }
            return MilestoneSections.TrackedMilestone(
                repository: binding.repo,
                title: binding.title,
                number: binding.number
            )
        }
        // Raw observations, not the list's first-occurrence dedupe: the builder has to see the newer
        // merged/cleared copy of a pull request that the panel's list would have collapsed away.
        return MilestoneSections.build(
            rows: Self.rawRows(in: snapshot) + profileViewRows,
            tracked: tracked,
            progress: milestoneProgressByMilestoneKey(),
            evaluations: evaluations,
            observationRound: observationRound,
            isBlocked: isBlocked
        )
    }

    /// Refreshes the counters for the milestones that need it, and leaves everything else untouched.
    ///
    /// A failed read changes nothing here: the previous numbers (if any) stay, with their original
    /// `fetchedAt`, and a milestone that has never been read stays absent. Recording the failure
    /// would be a second way to say "unknown", and the absence already says it.
    ///
    /// Each definition is resolved to its key *before* the await, and the result is stored under
    /// that key: a binding that changes while a request is in flight cannot have its old answer
    /// land on the new milestone.
    func refreshMilestones(
        _ definitions: [SavedViewDefinition],
        now: Date = Date(),
        maxAge: TimeInterval = SavedViewMilestoneCache.maxAge,
        fetch: SavedViewMilestoneFetch
    ) async {
        var attempted = Set<String>()
        for definition in milestoneCache.definitionsNeedingRefresh(definitions, now: now, maxAge: maxAge) {
            guard let key = SavedViewMilestoneCache.key(for: definition),
                  let number = definition.source.milestone?.number else { continue }
            guard attempted.insert(key).inserted else { continue }

            let repo = String(key.prefix { $0 != "#" })
            do {
                let summary = try await fetch(repo, number)
                milestoneCache.store(SavedViewMilestoneProgress(summary: summary), key: key, at: now)
            } catch {
                // Keep what we had. The reading ages; it is never replaced by zeroes.
                continue
            }
        }
    }
}
