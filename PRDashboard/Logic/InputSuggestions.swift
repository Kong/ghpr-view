import Foundation

/// Ranking for the list a text field offers under itself.
///
/// Three tiers, in this order: the candidate starts with what was typed, it contains what was
/// typed, its letters appear in order (so `gwcore` finds `gateway-core`). Within a tier the
/// caller's order is kept, which is why every source below hands over a sorted list: a rank that
/// re-sorted alphabetically would hide the case-insensitive ordering the user just saw.
enum CandidateMatching {
    /// The ranked list, at most `limit` long. An empty query offers the first `limit` candidates,
    /// so focusing a field shows something useful before a key is pressed.
    static func ranked(_ query: String, candidates: [String], limit: Int = 8) -> [String] {
        let unique = deduplicated(candidates)
        guard limit > 0 else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return Array(unique.prefix(limit)) }

        var prefixed: [String] = []
        var containing: [String] = []
        var fuzzy: [String] = []
        for candidate in unique {
            let haystack = candidate.lowercased()
            if haystack.hasPrefix(needle) {
                prefixed.append(candidate)
            } else if haystack.contains(needle) {
                containing.append(candidate)
            } else if isSubsequence(needle, of: haystack) {
                fuzzy.append(candidate)
            }
        }
        return Array((prefixed + containing + fuzzy).prefix(limit))
    }

    /// Trimmed, de-duplicated case-insensitively, keeping the first spelling seen. A blank entry is
    /// dropped rather than shown as an empty row.
    static func deduplicated(_ candidates: [String]) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            output.append(trimmed)
        }
        return output
    }

    /// Whether every character of `needle` appears in `haystack`, in order and possibly apart. Both
    /// are expected lowercased by the caller.
    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        guard !needle.isEmpty else { return true }
        var remainder = haystack[...]
        for character in needle {
            guard let found = remainder.firstIndex(of: character) else { return false }
            remainder = remainder[remainder.index(after: found)...]
        }
        return true
    }
}

/// The two halves of the `owner/name` string a milestone binding stores.
///
/// The editor asks for them as two fields (Organization, then Repository) because that is the
/// order GitHub itself uses, but nothing here changes what is persisted: the binding still holds
/// one `owner/name` string, so existing views, CLI imports and the Store's validation are untouched.
enum RepositoryName {
    /// Everything before the first slash, or `""` when the text carries no slash yet. A partially
    /// typed `sampleorg` therefore reads as an organization with no repository, which is exactly what
    /// the cascade shows.
    static func organization(of fullName: String) -> String {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.firstIndex(of: "/") else { return trimmed }
        return String(trimmed[trimmed.startIndex..<slash])
    }

    /// Everything after the first slash, or `""` when there is none. The remainder keeps later
    /// slashes: refusing them is the Store's job, and swallowing them here would hide a typo.
    static func name(of fullName: String) -> String {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.firstIndex(of: "/") else { return "" }
        return String(trimmed[trimmed.index(after: slash)...])
    }

    /// The `owner/name` string for two fields. One side empty yields the other side bare, so a
    /// half-filled form still reads back as what the person typed rather than as `sampleorg/`.
    static func joined(organization: String, name: String) -> String {
        let owner = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        let repository = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if owner.isEmpty { return repository }
        if repository.isEmpty { return owner }
        return "\(owner)/\(repository)"
    }
}

/// The candidate lists a Settings text field offers, assembled from state the app already holds.
///
/// Nothing in here performs a request: every list is a projection of the collected pull requests
/// and of the team rosters already written into the profiles document, so summoning a suggestion
/// cannot cost a GitHub call and works signed-out.
struct InputCandidateSource: Equatable {
    /// Full `owner/name` names, from the collected snapshot plus any repository a view already names.
    var repositories: [String]
    /// Logins on the collected pull requests.
    var authors: [String]
    /// Logins the collected snapshots know as reviewers: asked for a review, or having given a
    /// verdict. Read from the cache the Views runtime already evaluates, never collected here.
    var reviewers: [String]
    /// `(org, slug)` pairs plus their last synced logins, from the profiles document's team entries.
    var cachedTeams: [CachedTeam]

    struct CachedTeam: Equatable {
        var org: String
        var slug: String
        var logins: [String]

        init(org: String, slug: String, logins: [String] = []) {
            self.org = org
            self.slug = slug
            self.logins = logins
        }
    }

    init(
        repositories: [String] = [],
        authors: [String] = [],
        reviewers: [String] = [],
        cachedTeams: [CachedTeam] = []
    ) {
        self.repositories = repositories
        self.authors = authors
        self.reviewers = reviewers
        self.cachedTeams = cachedTeams
    }

    /// Organizations the person plausibly means: every owner of a repository this app has seen,
    /// then every organization a saved team lives in. Sorted case-insensitively, deduplicated.
    var organizations: [String] {
        var values = repositories.map(RepositoryName.organization(of:))
        values.append(contentsOf: cachedTeams.map(\.org))
        return Self.sorted(CandidateMatching.deduplicated(values))
    }

    /// Repositories under one organization, as full `owner/name` names. A blank organization
    /// offers nothing: the field it belongs to is waiting on its parent.
    func repositories(in organization: String) -> [String] {
        let owner = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return [] }
        let matching = repositories.filter {
            RepositoryName.organization(of: $0).compare(owner, options: .caseInsensitive) == .orderedSame
        }
        return Self.sorted(CandidateMatching.deduplicated(matching))
    }

    /// Team slugs cached for one organization.
    func teamSlugs(in organization: String) -> [String] {
        let owner = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return [] }
        let matching = cachedTeams
            .filter { $0.org.compare(owner, options: .caseInsensitive) == .orderedSame }
            .map(\.slug)
        return Self.sorted(CandidateMatching.deduplicated(matching))
    }

    /// Members of one cached team: what that roster synced, then the logins already in the draft,
    /// then the authors of the collected pull requests — the people most likely to be typed next.
    func members(inTeamSlug slug: String, organization: String, draftMembers: [String] = []) -> [String] {
        let owner = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        let synced = cachedTeams
            .filter {
                $0.slug.compare(wanted, options: .caseInsensitive) == .orderedSame
                    && (owner.isEmpty || $0.org.compare(owner, options: .caseInsensitive) == .orderedSame)
            }
            .flatMap(\.logins)
        return Self.sorted(CandidateMatching.deduplicated(synced + draftMembers + reviewers + authors))
    }

    /// Builds the source from what the app holds: the collected snapshot, every profile's saved
    /// team entry, and the milestone repositories the views already name.
    static func make(
        snapshot: LocalSnapshot?,
        profiles: [Profile],
        extraRepositories: [String] = [],
        reviewerLogins: [String] = []
    ) -> InputCandidateSource {
        var repositories = extraRepositories
        var authors: [String] = []
        if let snapshot {
            let rows = snapshot.pullRequests.authored
                + snapshot.pullRequests.reviewRequests
                + snapshot.pullRequests.mentioned
                + snapshot.pullRequests.directMentions
                + snapshot.pullRequests.mergedLast24h
            repositories.append(contentsOf: rows.map(\.repository))
            // `LocalPRSnapshot.author` is the only login the header row carries; reviewers come in
            // separately from the evaluator's evidence, so this reads what is actually known.
            authors.append(contentsOf: rows.map(\.author))
        }
        var teams: [CachedTeam] = []
        for profile in profiles {
            guard let team = profile.teamContext?.githubTeam else { continue }
            teams.append(CachedTeam(org: team.org, slug: team.slug, logins: team.logins))
        }
        return InputCandidateSource(
            repositories: CandidateMatching.deduplicated(repositories),
            authors: CandidateMatching.deduplicated(authors),
            reviewers: CandidateMatching.deduplicated(reviewerLogins),
            cachedTeams: teams
        )
    }

    private static func sorted(_ values: [String]) -> [String] {
        values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}
