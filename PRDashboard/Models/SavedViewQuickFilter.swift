import Foundation

// MARK: - Saved Views E · Quick Filter
//
// A filter is user state, not a query language. It has to survive a surface switch, a restart and a
// round where the view could not be read, so it is a value type with no reference to any pass.
//
// Two rules keep it honest:
//
// * **Stage and actor are compared as raw strings.** A stage added by a newer build is still
//   filterable, and `""` is not silently treated as "matches everything": an unknown raw value
//   matches only when the filter names it.
// * **Matching reads rows, not the PR behind them.** The filter never reaches for fields a row does
//   not carry, so it cannot disagree with what the surface displays.

struct SavedViewQuickFilter: Equatable, Sendable, Codable {
    /// Free text. Matched case-insensitively against `repository#number`, the title and the author.
    var text: String
    /// Raw stage strings (`ready`, `awaiting_review`, …). Empty means "any".
    var stages: Set<String>
    /// Raw turn strings (`me`, `author`, `reviewer`, …). Empty means "any".
    var actors: Set<String>
    /// Only rows that carry at least one blocking blocker.
    var onlyBlocking: Bool
    /// Merged rows are hidden by default: a saved view lists work, and merged work is not work.
    var includeMerged: Bool

    init(
        text: String = "",
        stages: Set<String> = [],
        actors: Set<String> = [],
        onlyBlocking: Bool = false,
        includeMerged: Bool = false
    ) {
        self.text = text
        self.stages = stages
        self.actors = actors
        self.onlyBlocking = onlyBlocking
        self.includeMerged = includeMerged
    }

    /// Whitespace-only text is not a filter: it must not make `isEmpty` false and resurrect an
    /// otherwise unused entry in the state document.
    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the user has narrowed nothing.
    ///
    /// This is not the same as "matching excludes nothing": a default filter still hides merged
    /// rows. `isEmpty` answers "should this be stored / offered a Clear control", so the merged rule
    /// deliberately stays out of it.
    var isEmpty: Bool {
        trimmedText.isEmpty && stages.isEmpty && actors.isEmpty && !onlyBlocking && !includeMerged
    }

    /// True when the user has narrowed the list, so a surface can say so (and offer "clear").
    var isActive: Bool { !isEmpty }

    mutating func clear() {
        self = SavedViewQuickFilter()
    }

    /// Whether one row passes. Every clause is independent: a row must pass all of them.
    func matches(
        repository: String,
        number: Int,
        title: String,
        authorLogin: String?,
        stageRaw: String,
        actorRaw: String,
        hasBlockingBlocker: Bool,
        mergedAt: Date?
    ) -> Bool {
        if !includeMerged, mergedAt != nil { return false }
        if !stages.isEmpty, !stages.contains(stageRaw) { return false }
        if !actors.isEmpty, !actors.contains(actorRaw) { return false }
        if onlyBlocking, !hasBlockingBlocker { return false }

        let needle = trimmedText
        guard !needle.isEmpty else { return true }
        // A bare number addresses exactly one PR: "4" must not match 42, and it must not match a
        // title that happens to contain a 4 either. Digits are an address, not free text.
        if let wanted = Int(needle) { return wanted == number }
        // `owner/repo#123` narrows to one row; the repository and number share one syntax rather
        // than needing a second query grammar.
        let address = "\(repository)#\(number)"
        if address.range(of: needle, options: .caseInsensitive) != nil { return true }
        if title.range(of: needle, options: .caseInsensitive) != nil { return true }
        if let authorLogin, authorLogin.range(of: needle, options: .caseInsensitive) != nil { return true }
        return false
    }
}

extension SavedViewQuickFilter {
    /// Stage options for a picker: the raw values present in the rows, sorted, plus any raw value
    /// the filter already names. The second half matters because a filter set on another surface
    /// must stay visible even when this round's rows no longer contain that stage.
    func stageOptions(in stageRaws: [String]) -> [String] {
        Set(stageRaws).union(stages).sorted()
    }

    func actorOptions(in actorRaws: [String]) -> [String] {
        Set(actorRaws).union(actors).sorted()
    }
}
