import Foundation

// MARK: - All overview · what a one-section All offers
//
// `All` draws one section per pinned view. When the active profile pinned nothing beyond the fixed
// first slot there is nothing to draw, and the overview has to say what to do about it instead of
// leaving a blank pane that reads as "there is nothing to review". The wording is decided here, from
// the profile kind, so the menu bar panel and the Workspace cannot say two different things.

/// One button the only-`All` guide offers.
///
/// Both actions are the routing contract (#68 msg=462bf151): they end in Settings → Views for the
/// **current** profile, and the recommended preset only fills that profile's draft — nothing is
/// written until Save there. This type names the action; the surface supplies the host, so nothing
/// here knows about windows, navigation or Settings.
enum AllGuideAction: String, Equatable, Sendable {
    /// `AppPresentation.profileSettings(.editViews)`
    case editViews
    /// `AppPresentation.profileSettings(.applyRecommendedViews)`
    case applyRecommendedViews

    var title: String {
        switch self {
        case .editViews: return "Choose Views…"
        case .applyRecommendedViews: return "Use Recommended Views"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .editViews: return "all-guide-edit-views"
        case .applyRecommendedViews: return "all-guide-recommended-views"
        }
    }

    /// The recommended preset fills a draft, so the help text says so rather than implying the click
    /// already changed what `All` shows.
    var help: String {
        switch self {
        case .editViews: return "Open Views settings for this profile"
        case .applyRecommendedViews:
            return "Fill this profile's draft with the recommended views, then Save"
        }
    }
}

/// The only-`All` guide: a headline, one sentence of what to do, and the same two actions in both
/// profile kinds.
struct AllGuidePresentation: Equatable, Sendable {
    let title: String
    let detail: String
    let actions: [AllGuideAction]

    static func singleSlot(for kind: ProfileKind) -> AllGuidePresentation {
        switch kind {
        case .personal:
            return AllGuidePresentation(
                title: "All is showing My PRs only",
                detail: "Pin a view in Views settings and its section joins this list. A pull request that sits in two views is counted once.",
                actions: [.editViews, .applyRecommendedViews]
            )
        case .team:
            // A team profile has no fixed authored section, so nothing at all is drawn here: saying
            // "showing X only" would name a section this profile does not have.
            return AllGuidePresentation(
                title: "All has no sections yet",
                detail: "A team profile's All lists the views you pinned, so nothing is drawn until one is. Pin a view to show it here.",
                actions: [.editViews, .applyRecommendedViews]
            )
        }
    }
}

// MARK: - The bar's fixed `All` slot

/// What the menu bar draws on its fixed `All` slot.
///
/// The slot used to read "every open pull request this round", which is not what `All` now shows: its
/// sections are views, a view's rows are filtered, and one pull request can sit in two sections. The
/// number here is the projection's de-duplicated union, tagged with the projection's own completeness,
/// so the bar and the sections under it cannot disagree. Other slots, the status item and the
/// CLI/MCP readings keep their own values.
enum AllSlotReading {
    static func reading(for overview: AllOverview) -> SlotReading {
        let identities = overview.sections.reduce(into: Set<PullRequestIdentity>()) { union, section in
            union.formUnion(section.identities)
        }
        switch overview.total {
        case .complete(let count):
            return SlotReading(
                count: count,
                coverage: .known,
                countedIdentities: identities,
                filterIdentities: [],
                hasSubFilter: false
            )
        case .incomplete(let partial):
            // The rows that were read stay useful, but the number must not read as final.
            return SlotReading(
                count: partial,
                coverage: .incomplete,
                countedIdentities: identities,
                filterIdentities: [],
                hasSubFilter: false
            )
        case .unknown:
            // No number rather than a smaller one that looks complete.
            return SlotReading(
                count: nil,
                coverage: .incomplete,
                countedIdentities: [],
                filterIdentities: [],
                hasSubFilter: false
            )
        }
    }
}
