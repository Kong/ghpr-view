import Foundation

// MARK: - Saved Views · the `builtin-milestones` aggregate
//
// One built-in view over many milestones: the open pull requests this build already tracks, grouped
// under the milestone they belong to, plus the milestones the active profile tracks even when no
// collected pull request carries them yet.
//
// Three rules decide what may be shown, each because the alternative is a plausible guess:
//
// * **Only open pull requests.** A merged or closed pull request is not work left in a milestone,
//   whatever milestone it was filed under.
// * **Only rows whose milestone evidence answered.** `milestoneKnown == true` means a read said
//   either "this milestone" or "no milestone". A cache written before the evidence existed carries a
//   title kept for display; filing such a row under it is how a removed milestone comes back to life.
//   Those rows are counted as unplaced instead of being silently dropped, so a surface can say its
//   grouping is incomplete rather than pretend it is exact.
// * **No invented values.** A due date or an open count is shown only when the milestone cache has
//   actually read one. Absent stays absent; it is never folded into "due today" or "zero".
//
// Everything here is a pure function of its inputs: no clock, no I/O, no view lookup. The UI decides
// how to draw a section, this file only decides what the sections are and in which order.
enum MilestoneSections {

    /// A milestone the active profile tracks, as its milestone views describe it.
    ///
    /// `number` is optional on purpose: an older binding may name only a title, and a title can be
    /// renamed while a number cannot. When both are known the number is authoritative.
    struct TrackedMilestone: Equatable, Sendable {
        let repository: String
        let title: String
        let number: Int?

        init(repository: String, title: String, number: Int? = nil) {
            self.repository = repository
            self.title = title
            self.number = number
        }
    }

    /// One pull request under a section. The snapshot travels whole so the caller draws the same
    /// `PRRowView` card the `All` list uses instead of a reduced copy that could disagree with it.
    struct Row: Equatable, Sendable {
        let identity: String
        let repository: String
        let number: Int
        let snapshot: LocalPRSnapshot
        /// This round's judgement of the row, carried whole so the card and the existing stage,
        /// actor and quick filters read the same answer the badge and the sort used.
        let stageRaw: String?
        let actorRaw: String?
        let blockers: [SavedViewAPIBlocker]
        /// Whether this round judged the pull request blocked. Injected rather than derived here:
        /// blocking depends on the profile's rules and the viewer, neither of which this layer owns.
        let isBlocked: Bool
    }

    /// One milestone's section, ready for a header and a list.
    struct Section: Equatable, Sendable {
        /// Stable across rounds: the milestone number when known, the lower-cased title otherwise.
        let id: String
        let repository: String
        let title: String
        let number: Int?
        /// Read from the milestone cache, never inferred from the rows.
        let dueOn: Date?
        /// True when the active profile tracks this milestone directly, false when it was discovered
        /// from the collected pull requests alone.
        let isTracked: Bool
        let rows: [Row]
        /// The milestone's partner-wide open count, when the cache has read one. `rows.count` is what
        /// this build tracks; this number is what the milestone holds, and they are allowed to differ.
        let cachedOpenCount: Int?

        var openCount: Int { rows.count }
        var blockedCount: Int { rows.lazy.filter(\.isBlocked).count }
    }

    struct Result: Equatable, Sendable {
        let sections: [Section]
        /// Tracked milestones whose repository could not be read as `owner/repo`, and were therefore
        /// not put in a section. A broken binding is reported rather than silently dropped.
        let droppedTrackedMilestones: Int
        /// Open rows whose milestone evidence never answered. They are in no section, and a surface
        /// that draws these sections may say the grouping is incomplete because of them.
        let unplacedRowCount: Int
        /// Milestones the cache read as closed. Their rows are not work left in a milestone, so the
        /// section is left out — counted here so the omission is visible, never silent.
        let excludedClosedMilestones: Int
    }

    // MARK: - Building

    /// - Parameters:
    ///   - rows: every observation this build has, in any order. The newest observation of one pull
    ///     request wins **before** anything else is judged: an older `OPEN` row must not outvote a
    ///     newer merged one, nor an older milestone title a cleared one.
    ///   - tracked: the active profile's milestone bindings.
    ///   - progress: the milestone cache's readings, keyed `owner/repo#number`.
    ///   - observationRound: the collection round an observation came from, when the caller counts
    ///     rounds. Used only to break a tie on `updatedAt`, because a round knows the order the
    ///     clock does not.
    ///   - isBlocked: this round's blocking judgement for a row, injected because blocking depends on
    ///     the profile's rules and the viewer.
    static func build(
        rows: [LocalPRSnapshot],
        tracked: [TrackedMilestone] = [],
        progress: [String: SavedViewMilestoneProgress] = [:],
        /// This round's per-PR evaluation, keyed `owner/repo#number` in any repository spelling. The
        /// row carries it so stage, actor and blockers come from the same pass as the section sort —
        /// a second evaluation would be a second answer.
        evaluations: [String: SavedViewEvaluationInput] = [:],
        observationRound: (LocalPRSnapshot) -> Int? = { _ in nil },
        isBlocked: (LocalPRSnapshot) -> Bool = { _ in false }
    ) -> Result {
        // Repository spelling is not identity: a binding may say `sampleorg/sampleorg` while the cache says
        // `SampleOrg/sampleorg`. Normalising the keys once means a due date, a count or a closed state is not
        // lost because someone capitalised the owner differently somewhere upstream.
        let progress = normalisedProgress(progress)
        let evaluations = normalisedEvaluations(evaluations)
        var builders: [String: Builder] = [:]
        var droppedTracked = 0

        for milestone in tracked {
            guard let repo = repositoryParts(milestone.repository)?.display,
                  let title = nonEmpty(milestone.title) else {
                droppedTracked += 1
                continue
            }
            let cached = milestone.number.flatMap { number in
                progress[progressKey(repository: repo, number: number)]
            }
            // The cache's title is the one a read returned; the binding's title may predate a rename.
            // Both are kept as aliases so rows collected either side of the rename land together.
            let effectiveTitle = cached.flatMap { nonEmpty($0.title) } ?? title
            let builder = Builder(
                repository: repo,
                title: effectiveTitle,
                number: milestone.number,
                dueOn: cached?.dueOn,
                cachedOpenCount: cached?.openCount,
                state: cached?.state,
                isTracked: true
            )
            let key = builder.key
            if builders[key] == nil {
                builders[key] = builder
            } else {
                // The same milestone tracked twice: the numbered binding wins over the title-only one,
                // because the number is the fact that survives a rename.
                builders[key]?.merge(builder, preferring: .incoming)
            }
            for alias in [title, effectiveTitle] {
                builders[key]?.aliases.insert(aliasKey(repository: repo, title: alias))
            }
        }

        // A numbered binding and a title-only binding for the same milestone are one section, but only
        // when exactly one numbered candidate exists. Two distinct numbers that happen to share a title
        // are two milestones, and merging them would invent a relationship the data does not state.
        mergeUniquelyMatchableAliases(&builders)

        // Discovered milestones that the profile does not track still get a section: the view exists
        // to aggregate everything the cache knows, and a milestone nobody pinned is not less real.
        var unplaced = 0
        var index = aliasIndex(builders)
        for row in latestObservations(rows, round: observationRound) {
            guard isOpen(row) else { continue }
            guard row.milestoneKnown == true else {
                unplaced += 1
                continue
            }
            guard let repo = repositoryParts(row.repository)?.display,
                  let title = nonEmpty(row.milestoneTitle ?? "") else { continue }

            let aliasKey = aliasKey(repository: repo, title: title)
            let builder: Builder
            let owners = (index[aliasKey] ?? [])
                .filter { builders[$0] != nil }
                .sorted()
            // One alias, several milestones: the row belongs to the one whose *current* title is the
            // one the row carries. That is what tells a renamed milestone from the row that still
            // points at the old name. Anything still ambiguous stays unplaced — a guess here silently
            // moves a pull request into a milestone nobody said it was in.
            let exact = owners.filter { owner in
                builders[owner]?.title.compare(title, options: .caseInsensitive) == .orderedSame
            }
            if exact.count > 1 || (exact.isEmpty && owners.count > 1) {
                unplaced += 1
                continue
            }
            if !owners.isEmpty {
                builder = builders[exact.first ?? owners[0]]!
            } else {
                let cached = uniqueReading(for: repo, title: title, in: progress)
                builder = Builder(
                    repository: repo,
                    title: title,
                    number: nil,
                    dueOn: cached?.dueOn,
                    cachedOpenCount: cached?.openCount,
                    state: cached?.state,
                    isTracked: false
                )
                builders[builder.key] = builder
                index[aliasKey, default: []].insert(builder.key)
            }
            let member = Row(
                identity: identity(of: row),
                repository: repo,
                number: row.number,
                snapshot: row,
                stageRaw: evaluations[identity(of: row)]?.stageRaw,
                actorRaw: evaluations[identity(of: row)]?.actorRaw,
                blockers: evaluations[identity(of: row)]?.blockers ?? [],
                isBlocked: evaluations[identity(of: row)].map { input in
                    input.blockers.contains(where: \.isBlocking)
                } ?? isBlocked(row)
            )
            builders[builder.key]?.rows.append(member)
        }

        var excludedClosed = 0
        let sections = builders.values
            .filter { builder in
                if builder.state == .closed {
                    excludedClosed += 1
                    return false
                }
                return true
            }
            .map { $0.section() }
            .sorted(by: precedes)
        return Result(
            sections: sections,
            droppedTrackedMilestones: droppedTracked,
            unplacedRowCount: unplaced,
            excludedClosedMilestones: excludedClosed
        )
    }

    /// The section a pull request belongs to, as a stable id. Numbered milestones use the number —
    /// the one fact a rename cannot change — and title-only ones fall back to the lower-cased title.
    static func sectionID(repository: String, title: String, number: Int?) -> String {
        let repo = repositoryParts(repository)?.display.lowercased() ?? repository.lowercased()
        if let number { return "milestone:\(repo)#\(number)" }
        return "milestone:\(repo)#title:\(title.lowercased())"
    }

    // MARK: - Ordering

    /// Sections: due first-nearest, undated last, then the most blocked, then a stable spelling tie.
    ///
    /// The tie-break is on values that do not move between rounds, so two rounds that saw the same
    /// milestones draw them in the same order and a list does not reshuffle under the reader.
    private static func precedes(_ lhs: Section, _ rhs: Section) -> Bool {
        switch (lhs.dueOn, rhs.dueOn) {
        case let (left?, right?) where left != right:
            return left < right
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            break
        }
        if lhs.blockedCount != rhs.blockedCount { return lhs.blockedCount > rhs.blockedCount }
        let byRepo = lhs.repository.compare(rhs.repository, options: .caseInsensitive)
        if byRepo != .orderedSame { return byRepo == .orderedAscending }
        let byTitle = lhs.title.compare(rhs.title, options: .caseInsensitive)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return lhs.id < rhs.id
    }

    // MARK: - Rows

    /// One observation per pull request: the newest by `updatedAt`, with the collection round as the
    /// tie-break.
    ///
    /// This runs **before** any judgement, because judging first is what lets a stale row decide: an
    /// older `OPEN` observation of a pull request that has since merged would otherwise be the one that
    /// passes the open filter, and an older milestone title the one that decides its section. Ties on
    /// `updatedAt` fall to the higher round — a round knows an order the clock cannot — and a known
    /// round beats an unknown one. Two fully unknown observations leave the first in place, which is
    /// stable because the caller's order is the only evidence there is.
    private static func latestObservations(
        _ rows: [LocalPRSnapshot],
        round: (LocalPRSnapshot) -> Int?
    ) -> [LocalPRSnapshot] {
        var chosen: [String: LocalPRSnapshot] = [:]
        for row in rows {
            let key = identity(of: row)
            guard let existing = chosen[key] else {
                chosen[key] = row
                continue
            }
            if isNewer(row, than: existing, round: round) {
                chosen[key] = row
            }
        }
        return chosen.keys.sorted().compactMap { chosen[$0] }
    }

    private static func isNewer(
        _ lhs: LocalPRSnapshot,
        than rhs: LocalPRSnapshot,
        round: (LocalPRSnapshot) -> Int?
    ) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        switch (round(lhs), round(rhs)) {
        case let (left?, right?): return left > right
        case (.some, .none): return true
        case (.none, .some), (.none, .none): return false
        }
    }

    private static func isOpen(_ row: LocalPRSnapshot) -> Bool {
        row.state.caseInsensitiveCompare(PRState.open.rawValue) == .orderedSame
    }

    private static func identity(of row: LocalPRSnapshot) -> String {
        let repo = repositoryParts(row.repository)?.key ?? row.repository.lowercased()
        return "\(repo)#\(row.number)"
    }

    private static func progressKey(repository: String, number: Int) -> String {
        let repo = repositoryParts(repository)?.key ?? repository.lowercased()
        return "\(repo)#\(number)"
    }

    /// The round's evaluations re-keyed on the normalised identity, so a caller that keyed them with
    /// the snapshot's own spelling still reaches the row the aggregate built.
    private static func normalisedEvaluations(
        _ evaluations: [String: SavedViewEvaluationInput]
    ) -> [String: SavedViewEvaluationInput] {
        var result: [String: SavedViewEvaluationInput] = [:]
        for key in evaluations.keys.sorted() {
            guard let input = evaluations[key],
                  let hash = key.lastIndex(of: "#"),
                  let number = Int(key[key.index(after: hash)...]) else { continue }
            let repo = String(key[..<hash])
            result[progressKey(repository: repo, number: number)] = input
        }
        return result
    }

    /// The cache re-keyed on normalised `owner/repo#number`, newest reading winning a collision.
    ///
    /// Two spellings of one repository are one milestone, and the reading that was made later is the
    /// one that knows about a rename or a close. Taking the first would let an older entry keep a
    /// section alive after it was read as closed.
    private static func normalisedProgress(
        _ progress: [String: SavedViewMilestoneProgress]
    ) -> [String: SavedViewMilestoneProgress] {
        var result: [String: SavedViewMilestoneProgress] = [:]
        for key in progress.keys.sorted() {
            guard let reading = progress[key],
                  let hash = key.lastIndex(of: "#"),
                  let number = Int(key[key.index(after: hash)...]) else { continue }
            let repo = String(key[..<hash])
            let normalised = progressKey(repository: repo, number: number)
            if let existing = result[normalised],
               let existingAt = existing.fetchedAt, let incomingAt = reading.fetchedAt,
               existingAt >= incomingAt {
                continue
            }
            result[normalised] = reading
        }
        return result
    }

    /// The one reading whose title matches this repository and title, or nil when several distinct
    /// milestones share the title. A discovered (untracked) section has no number to tell them apart,
    /// so borrowing the first entry's due date or closed state would describe the wrong milestone.
    private static func uniqueReading(
        for repository: String,
        title: String,
        in progress: [String: SavedViewMilestoneProgress]
    ) -> SavedViewMilestoneProgress? {
        let matches = progress.keys.sorted().compactMap { key -> SavedViewMilestoneProgress? in
            guard let reading = progress[key],
                  nonEmpty(reading.repository) != nil,
                  reading.repository.caseInsensitiveCompare(repository) == .orderedSame,
                  nonEmpty(reading.title)?.caseInsensitiveCompare(title) == .orderedSame else { return nil }
            return reading
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    private static func aliasKey(repository: String, title: String) -> String {
        let repo = repositoryParts(repository)?.key ?? repository.lowercased()
        return "\(repo)\u{0}\(title.lowercased())"
    }

    /// Which section ids each alias names. Built from the builders rather than maintained beside them,
    /// so a merge cannot leave a stale owner behind.
    private static func aliasIndex(_ builders: [String: Builder]) -> [String: Set<String>] {
        var index: [String: Set<String>] = [:]
        for key in builders.keys.sorted() {
            for alias in builders[key]?.aliases ?? [] {
                index[alias, default: []].insert(key)
            }
        }
        return index
    }

    /// Folds a title-only binding into the one numbered binding that shares its title, so a profile
    /// that tracks a milestone twice — once by number, once by title — is one section.
    ///
    /// Only a **unique** numbered candidate is merged into. Two different numbers that happen to share
    /// a title are two milestones; picking one would be a guess about which the profile meant, and an
    /// arbitrary one at that.
    private static func mergeUniquelyMatchableAliases(_ builders: inout [String: Builder]) {
        var index = aliasIndex(builders)
        for alias in index.keys.sorted() {
            let owners = index[alias]?.filter { builders[$0] != nil }.sorted() ?? []
            guard owners.count > 1 else { continue }
            let numbered = owners.filter { builders[$0]?.number != nil }
            let unnumbered = owners.filter { builders[$0]?.number == nil }
            guard numbered.count == 1, let target = numbered.first, !unnumbered.isEmpty else { continue }
            for source in unnumbered {
                guard let moving = builders[source], var destination = builders[target] else { continue }
                // The numbered binding is the display title: it carries the cache's `effectiveTitle`
                // when a milestone was renamed. A title-only twin still names the milestone by its
                // old spelling, so letting `.incoming` take the title would fold the rename back to
                // the name the profile wrote before the read. Keep the numbered side's facts and take
                // only the rows (observations, not a title preference) from the title-only twin.
                destination.merge(moving, preferring: .existing)
                destination.rows.append(contentsOf: moving.rows)
                builders[target] = destination
                builders.removeValue(forKey: source)
            }
            index = aliasIndex(builders)
        }
    }

    private static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `owner/repo` as two non-empty components. `key` is for identity (lower-cased), `display` keeps
    /// the spelling the caller passed so a header reads the way GitHub spells it.
    private static func repositoryParts(_ repository: String) -> (key: String, display: String)? {
        let trimmed = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (trimmed.lowercased(), trimmed)
    }

    // MARK: - Accumulator

    /// Which side's facts win when two builders describe the same milestone.
    private enum MergePreference {
        /// The value already in the accumulator keeps the fields it set first.
        case existing
        /// The value being merged in fills gaps and may replace an equal-priority field.
        case incoming
    }

    private struct Builder {
        var repository: String
        var title: String
        var number: Int?
        var dueOn: Date?
        var cachedOpenCount: Int?
        var state: MilestoneSummary.State?
        var isTracked: Bool
        var aliases: Set<String> = []
        var rows: [Row] = []

        var key: String {
            MilestoneSections.sectionID(repository: repository, title: title, number: number)
        }

        /// Keeps the numbered identity and the first real reading of each field; a tracked binding is
        /// never demoted to "discovered" because a bare title happened to arrive afterwards.
        mutating func merge(_ other: Builder, preferring preference: MergePreference) {
            if number == nil, let otherNumber = other.number { number = otherNumber }
            if dueOn == nil, let otherDue = other.dueOn { dueOn = otherDue }
            if cachedOpenCount == nil, let otherCount = other.cachedOpenCount { cachedOpenCount = otherCount }
            if state == nil, let otherState = other.state { state = otherState }
            if other.isTracked { isTracked = true }
            aliases.formUnion(other.aliases)
            switch preference {
            case .existing:
                break
            case .incoming:
                // The incoming builder is the more specific one (a numbered binding, or the one that
                // was just reconciled with a read), so its title is the display title. Rows accumulate
                // either way: they are observations, not a preference.
                if nonEmptyLike(other.title) != nil { title = other.title }
                rows.append(contentsOf: other.rows)
            }
        }

        private func nonEmptyLike(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        func section() -> Section {
            Section(
                id: key,
                repository: repository,
                title: title,
                number: number,
                dueOn: dueOn,
                isTracked: isTracked,
                // Newest activity first, then a stable number tie-break: the card order never
                // depends on the order the sections were assembled in.
                rows: rows.sorted { lhs, rhs in
                    if lhs.snapshot.updatedAt != rhs.snapshot.updatedAt {
                        return lhs.snapshot.updatedAt > rhs.snapshot.updatedAt
                    }
                    return lhs.number < rhs.number
                },
                cachedOpenCount: cachedOpenCount
            )
        }
    }
}
