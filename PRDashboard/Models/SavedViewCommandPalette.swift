import Foundation

// MARK: - Saved Views H · Command Palette
//
// A palette is a parser plus a lookup over what this round already holds. It never fetches:
// `v` searches the active profile's catalog, `ms` searches cached milestone progress and
// sections, and anything else filters the cached rows of every view in the round.
//
// Two rules keep it honest:
//
// * **Absent stays absent.** A milestone with unread counts says its progress is unknown and a
//   view whose membership is unknown does not contribute rows. Neither is folded into zero.
// * **The cache filter says what it means.** `ci:fail`, `@login` and `stage:` read the fields a
//   cached row actually carries; an unknown `ci:` or empty `stage:` is reported, not ignored.

enum SavedViewPaletteQueryMode: Equatable, Sendable {
    case empty
    case views
    case milestones
    case cacheFilter
}

struct SavedViewPaletteQuery: Equatable, Sendable {
    let mode: SavedViewPaletteQueryMode
    let text: String
}

enum SavedViewPaletteMode: Equatable, Sendable {
    case hint
    case views
    case milestones
    case cacheFilter
}

enum SavedViewPaletteAction: Equatable, Sendable {
    /// Select the view in the active profile and show it in the workspace.
    case selectView(viewID: String)
    /// Open the Milestones aggregate narrowed to the milestone section that matched.
    case openMilestoneSection(sectionID: String, title: String)
    /// Select the view that owns the row and open that row's detail column.
    case openPR(viewID: String, repository: String, number: Int)
}

struct SavedViewPaletteEntry: Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let detail: String?
    let action: SavedViewPaletteAction
}

struct SavedViewPaletteResult: Equatable, Sendable {
    let mode: SavedViewPaletteMode
    let entries: [SavedViewPaletteEntry]
    let note: String?

    static let hint = SavedViewPaletteResult(
        mode: .hint,
        entries: [],
        note: String(localized: "Type v <name> for a view, ms <milestone> for progress, or @author ci:fail to filter cached rows.")
    )
}

/// What the palette reads. Built from the active profile's stream, never from another profile.
struct SavedViewPaletteInput: Equatable, Sendable {
    let views: [SavedViewDefinition]
    let evaluations: [String: SavedViewEvaluation]
    let milestones: MilestoneViewData
    /// Each view's stored quick filter, so the cache filter only offers rows the owning view
    /// actually shows. A row the workspace would hide is not a detail it can open.
    let filters: [String: SavedViewQuickFilter]
    /// The milestone cache's readings, keyed `owner/repo#number`, for milestones that only exist
    /// as a cached section (no milestone view to carry an evaluation's progress).
    let milestoneProgress: [String: SavedViewMilestoneProgress]

    init(
        views: [SavedViewDefinition],
        evaluations: [String: SavedViewEvaluation],
        milestones: MilestoneViewData = .empty,
        filters: [String: SavedViewQuickFilter] = [:],
        milestoneProgress: [String: SavedViewMilestoneProgress] = [:]
    ) {
        self.views = views
        self.evaluations = evaluations
        self.milestones = milestones
        self.filters = filters
        self.milestoneProgress = milestoneProgress
    }
}

/// A parsed cache filter. Free text is split on whitespace outside double quotes so a title can
/// be searched as one phrase.
struct SavedViewPaletteFilterTerms: Equatable, Sendable {
    var author: String?
    var requireBlocking = false
    var ciFail = false
    var ciPass = false
    var ciPending = false
    var stage: String?
    var terms: [String] = []
}

enum SavedViewPaletteFilterParse: Equatable, Sendable {
    case empty
    case invalid(String)
    case valid(SavedViewPaletteFilterTerms)
}

enum SavedViewCommandPalette {
    static let maximumEntries = 60

    static func parse(_ raw: String) -> SavedViewPaletteQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SavedViewPaletteQuery(mode: .empty, text: "") }
        let lower = trimmed.lowercased()
        if lower == "v" { return SavedViewPaletteQuery(mode: .views, text: "") }
        if lower.hasPrefix("v ") || lower.hasPrefix("v\t") {
            return SavedViewPaletteQuery(
                mode: .views,
                text: String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        if lower == "ms" { return SavedViewPaletteQuery(mode: .milestones, text: "") }
        if lower.hasPrefix("ms ") || lower.hasPrefix("ms\t") {
            return SavedViewPaletteQuery(
                mode: .milestones,
                text: String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return SavedViewPaletteQuery(mode: .cacheFilter, text: trimmed)
    }

    static func resolve(_ raw: String, input: SavedViewPaletteInput) -> SavedViewPaletteResult {
        let query = parse(raw)
        switch query.mode {
        case .empty:
            return .hint
        case .views:
            return resolveViews(query.text, input: input)
        case .milestones:
            return resolveMilestones(query.text, input: input)
        case .cacheFilter:
            return resolveCacheFilter(query.text, input: input)
        }
    }

    // MARK: - v

    private static func resolveViews(_ raw: String, input: SavedViewPaletteInput) -> SavedViewPaletteResult {
        let tokens = raw.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let visible = input.views.filter { !$0.isHidden }
        let matched = visible.filter { definition in
            guard !tokens.isEmpty else { return true }
            let haystack = "\(definition.name) \(definition.id)".lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
        let entries = matched.map { definition in
            SavedViewPaletteEntry(
                id: "view:\(definition.id)",
                title: definition.name,
                subtitle: definition.id,
                detail: kindLabel(definition.kind),
                action: .selectView(viewID: definition.id)
            )
        }
        let note: String?
        if visible.isEmpty {
            note = String(localized: "This profile has no views.")
        } else if entries.isEmpty {
            note = String(localized: "No view matches “\(raw)”.")
        } else {
            note = nil
        }
        return SavedViewPaletteResult(mode: .views, entries: Array(entries.prefix(maximumEntries)), note: note)
    }

    private static func kindLabel(_ kind: SavedViewKind) -> String {
        switch kind {
        case .builtin: return String(localized: "Built-in")
        case .search: return String(localized: "Search")
        case .milestone: return String(localized: "Milestone")
        }
    }

    // MARK: - ms

    private struct MilestoneCandidate {
        let key: String
        let viewID: String
        let repository: String
        let title: String
        let number: Int?
        let haystack: String
    }

    private static func resolveMilestones(_ raw: String, input: SavedViewPaletteInput) -> SavedViewPaletteResult {
        let tokens = raw.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var emittedKeys = Set<String>()
        var entries: [SavedViewPaletteEntry] = []

        // Milestone views first: their evaluated progress carries the complete counters.
        for definition in input.views where definition.kind == .milestone && !definition.isHidden {
            let evaluation = input.evaluations[definition.id]
            let progress = evaluation?.progress
            let repository = progress?.repository ?? definition.source.milestone?.repo ?? ""
            let title = progress?.title ?? definition.source.milestone?.title ?? definition.name
            let number = definition.source.milestone?.number
            let key = milestoneKey(repository: repository, title: title, number: number)
            emittedKeys.insert(key)
            let haystack = "\(title) \(repository) \(number.map(String.init) ?? "") \(definition.name) \(definition.id)".lowercased()
            guard tokens.allSatisfy({ haystack.contains($0) }) else { continue }
            entries.append(milestoneViewEntry(
                definition: definition,
                evaluation: evaluation,
                repository: repository,
                title: title,
                number: number
            ))
        }

        // Cached sections that no milestone view describes: the reading and the grouped rows are
        // what the cache holds for them, so the entry says progress and blocked (or that they are
        // unknown) and selecting one lands on the Milestones view narrowed to that section.
        // Without a visible built-in Milestones view there is no place for that jump to land, so
        // a cached-only section is not offered at all.
        let milestonesVisible = input.views.contains {
            $0.id == BuiltinViews.milestonesID && !$0.isHidden
        }
        for section in input.milestones.sections where milestonesVisible {
            let number = sectionNumber(section)
            let key = milestoneKey(repository: section.repository, title: section.title, number: number)
            guard !emittedKeys.contains(key) else { continue }
            let haystack = "\(section.title) \(section.repository) \(number.map(String.init) ?? "")".lowercased()
            guard tokens.allSatisfy({ haystack.contains($0) }) else { continue }
            emittedKeys.insert(key)
            let reading = milestoneProgressReading(
                repository: section.repository,
                title: section.title,
                number: number,
                in: input.milestoneProgress
            )
            var details: [String] = []
            details.append(reading.map(progressText) ?? String(localized: "Progress unknown"))
            if input.milestones.groupingMayBeIncomplete {
                details.append(String(localized: "Blocked unknown"))
            } else {
                let blocked = section.rows.lazy.filter(\.isBlocked).count
                details.append(String(localized: "\(blocked) blocked"))
            }
            entries.append(SavedViewPaletteEntry(
                id: "milestone:section:\(section.id)",
                title: section.title,
                subtitle: subtitle(repository: section.repository, number: number),
                detail: details.joined(separator: " · "),
                action: .openMilestoneSection(sectionID: section.id, title: section.title)
            ))
        }

        let note: String?
        if entries.isEmpty {
            if input.views.contains(where: { $0.kind == .milestone && !$0.isHidden })
                || (milestonesVisible && !input.milestones.sections.isEmpty) {
                note = String(localized: "No milestone matches “\(raw)”.")
            } else if !milestonesVisible,
                      input.views.contains(where: { $0.id == BuiltinViews.milestonesID && $0.isHidden }),
                      !input.milestones.sections.isEmpty {
                note = String(localized: "The Milestones view is hidden.")
            } else {
                note = String(localized: "No milestone data cached yet.")
            }
        } else {
            note = nil
        }
        return SavedViewPaletteResult(mode: .milestones, entries: Array(entries.prefix(maximumEntries)), note: note)
    }

    private static func milestoneKey(repository: String, title: String, number: Int?) -> String {
        let repo = repository.lowercased()
        if let number { return "\(repo)#\(number)" }
        return "\(repo)#\(title.lowercased())"
    }

    /// Sections keep the milestone number in their stable id (`repo#42`) when one was known;
    /// a title-only section's id carries the title instead and has no number to parse.
    private static func sectionNumber(_ section: MilestoneSectionViewData) -> Int? {
        guard !section.id.contains("#title:") else { return nil }
        guard let hash = section.id.lastIndex(of: "#") else { return nil }
        let suffix = section.id[section.id.index(after: hash)...]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(suffix)
    }

    private static func subtitle(repository: String, number: Int?) -> String {
        var parts = [repository]
        if let number { parts.append("#\(number)") }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The cache reading for a section: by `owner/repo#number` when the section has a number, or
    /// the one reading whose repository and title match when it is title-only. A section with no
    /// reading keeps "Progress unknown" rather than borrowing a neighbour's counters.
    private static func milestoneProgressReading(
        repository: String,
        title: String,
        number: Int?,
        in progress: [String: SavedViewMilestoneProgress]
    ) -> SavedViewMilestoneProgress? {
        if let number {
            let wanted = "\(repository.lowercased())#\(number)"
            if let exact = progress[wanted] { return exact }
            for (key, reading) in progress {
                guard let hash = key.lastIndex(of: "#"),
                      Int(key[key.index(after: hash)...]) == number else { continue }
                let repo = String(key[..<hash]).lowercased()
                if repo == repository.lowercased() { return reading }
            }
            return nil
        }
        let matches = progress.values.filter { reading in
            reading.repository.caseInsensitiveCompare(repository) == .orderedSame
                && reading.title.caseInsensitiveCompare(title) == .orderedSame
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func milestoneViewEntry(
        definition: SavedViewDefinition,
        evaluation: SavedViewEvaluation?,
        repository: String,
        title: String,
        number: Int?
    ) -> SavedViewPaletteEntry {
        var details: [String] = []
        if let progress = evaluation?.progress {
            details.append(progressText(progress))
        } else {
            details.append(String(localized: "Progress unknown"))
        }
        if let evaluation, evaluation.membershipKnown {
            let blocked = evaluation.prs.lazy.filter { $0.blockers.contains { $0.isBlocking } }.count
            details.append(String(localized: "\(blocked) blocked"))
        } else {
            details.append(String(localized: "Blocked unknown"))
        }
        return SavedViewPaletteEntry(
            id: "milestone:view:\(definition.id)",
            title: title.isEmpty ? definition.name : title,
            subtitle: subtitle(repository: repository, number: number),
            detail: details.joined(separator: " · "),
            action: .selectView(viewID: definition.id)
        )
    }

    /// `merged / (merged + open)` when both counts were read; anything less says unknown.
    static func progressText(_ progress: SavedViewMilestoneProgress) -> String {
        guard let completion = progress.completion,
              let denominator = progress.denominator,
              let merged = progress.mergedCount else {
            if progress.denominator == 0 {
                return String(localized: "No progress to show")
            }
            return String(localized: "Progress unknown")
        }
        let percent = Int((completion * 100).rounded())
        return String(localized: "\(percent)% · \(merged) merged / \(denominator) total")
    }

    // MARK: - Cache filter

    static func parseFilter(_ raw: String) -> SavedViewPaletteFilterParse {
        let tokens = filterTokens(raw)
        guard !tokens.isEmpty else { return .empty }
        var terms = SavedViewPaletteFilterTerms()
        for token in tokens {
            let lower = token.lowercased()
            if token.hasPrefix("@") {
                let login = String(token.dropFirst()).trimmingCharacters(in: .whitespaces)
                guard !login.isEmpty else { return .invalid(String(localized: "@ needs a login, for example @octocat")) }
                if terms.author != nil, terms.author?.lowercased() != login.lowercased() {
                    return .invalid(String(localized: "Only one @author can be used at a time."))
                }
                terms.author = login
            } else if lower.hasPrefix("ci:") {
                switch String(lower.dropFirst(3)) {
                case "fail":
                    terms.ciFail = true
                case "pass":
                    terms.ciPass = true
                case "pending":
                    terms.ciPending = true
                default:
                    return .invalid(String(localized: "ci: accepts fail, pass or pending."))
                }
            } else if lower == "blocked" {
                terms.requireBlocking = true
            } else if lower.hasPrefix("stage:") {
                let stage = String(lower.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                guard !stage.isEmpty else { return .invalid(String(localized: "stage: needs a value.")) }
                terms.stage = stage
            } else {
                terms.terms.append(token)
            }
        }
        return .valid(terms)
    }

    /// Whitespace-separated tokens; a double-quoted run stays one token with its quotes removed.
    static func filterTokens(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for character in raw {
            if character == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes, character.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func resolveCacheFilter(_ raw: String, input: SavedViewPaletteInput) -> SavedViewPaletteResult {
        switch parseFilter(raw) {
        case .empty:
            return .hint
        case .invalid(let message):
            return SavedViewPaletteResult(mode: .cacheFilter, entries: [], note: message)
        case .valid(let terms):
            guard input.evaluations.values.contains(where: \.membershipKnown) else {
                return SavedViewPaletteResult(
                    mode: .cacheFilter,
                    entries: [],
                    note: String(localized: "No cached round yet. Open the panel or refresh to collect pull requests.")
                )
            }
            var seen = Set<String>()
            var entries: [SavedViewPaletteEntry] = []
            for definition in input.views where !definition.isHidden {
                guard let evaluation = input.evaluations[definition.id], evaluation.membershipKnown else { continue }
                let quickFilter = input.filters[definition.id] ?? SavedViewQuickFilter()
                for pr in evaluation.prs {
                    let key = "\(pr.repository.lowercased())#\(pr.number)"
                    // The view's own quick filter decides what it shows; a row it hides cannot be
                    // opened as its detail. Matching comes before de-duplication so an earlier view
                    // that hides or filters the row does not stop a later view from owning it.
                    guard quickFilter.matches(
                        repository: pr.repository,
                        number: pr.number,
                        title: pr.title,
                        authorLogin: pr.authorLogin,
                        stageRaw: pr.stageRaw,
                        actorRaw: pr.actorRaw,
                        hasBlockingBlocker: pr.blockers.contains { $0.isBlocking },
                        mergedAt: pr.mergedAt
                    ) else { continue }
                    guard matches(terms, pr: pr) else { continue }
                    guard seen.insert(key).inserted else { continue }
                    entries.append(SavedViewPaletteEntry(
                        id: "row:\(definition.id):\(key)",
                        title: pr.title,
                        subtitle: "\(pr.repository)#\(pr.number)",
                        detail: rowDetail(pr),
                        action: .openPR(viewID: definition.id, repository: pr.repository, number: pr.number)
                    ))
                    if entries.count >= maximumEntries { break }
                }
                if entries.count >= maximumEntries { break }
            }
            let note: String? = entries.isEmpty ? String(localized: "No cached pull requests match.") : nil
            return SavedViewPaletteResult(mode: .cacheFilter, entries: entries, note: note)
        }
    }

    static func matches(
        _ terms: SavedViewPaletteFilterTerms,
        pr: SavedViewEvaluationPR
    ) -> Bool {
        if let author = terms.author {
            guard let login = pr.authorLogin, login.caseInsensitiveCompare(author) == .orderedSame else {
                return false
            }
        }
        if terms.requireBlocking, !pr.blockers.contains(where: \.isBlocking) { return false }
        if terms.ciFail, !pr.blockers.contains(where: { $0.kind == BlockerKind.ciFailed.rawValue }) {
            return false
        }
        if terms.ciPass {
            // The row's own rollup is the same fact PR search reads: `.success` is a pass, and no
            // checks read (nil) or an unknown rollup is not. A view-level gap does not turn a row
            // whose rollup was read into an unknown.
            guard CIStatus(rawValue: pr.ciStatus ?? "") == .success else { return false }
        }
        if terms.ciPending, !pr.blockers.contains(where: { $0.kind == BlockerKind.ciPending.rawValue }) {
            return false
        }
        if let stage = terms.stage, pr.stageRaw.caseInsensitiveCompare(stage) != .orderedSame {
            return false
        }
        for term in terms.terms {
            if let wanted = Int(term) {
                if wanted != pr.number { return false }
                continue
            }
            let address = "\(pr.repository)#\(pr.number)"
            let matchesAddress = address.range(of: term, options: .caseInsensitive) != nil
            let matchesTitle = pr.title.range(of: term, options: .caseInsensitive) != nil
            let matchesAuthor = pr.authorLogin?.range(of: term, options: .caseInsensitive) != nil
            if !matchesAddress, !matchesTitle, !matchesAuthor { return false }
        }
        return true
    }

    private static func rowDetail(_ pr: SavedViewEvaluationPR) -> String {
        var parts: [String] = []
        if let author = pr.authorLogin, !author.isEmpty { parts.append("@\(author)") }
        let blocking = pr.blockers.filter(\.isBlocking)
        if blocking.isEmpty {
            parts.append(pr.stageRaw)
        } else {
            parts.append(String(localized: "blocked: ") + blocking.map(\.kind).joined(separator: ", "))
        }
        return parts.joined(separator: " · ")
    }
}
