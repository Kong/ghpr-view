import Foundation

/// What the Saved Views panel feeds the projection, and why it is not simply "whatever the legacy
/// filters hold".
///
/// The panel that draws the saved bar has no funnel and no category switches. If it let the legacy
/// selections or category through, a filter the user cannot see would narrow the list under a bar
/// that says `All` — the panel would look empty for no visible reason. The legacy surfaces keep
/// their own behaviour: this only decides the input for the saved panel.
///
/// Kept as a value-producing function rather than a branch inside the view so the rule can be
/// tested without a running app: a regression here is invisible on a fresh launch, because a fresh
/// launch has no selections to leak.
enum SavedViewsPanelInput {
    /// The facet selections this surface may apply. The saved panel applies none: it offers no way
    /// to set or clear them, so applying them could only surprise.
    static func selections(
        _ legacy: [FacetFieldID: Set<String>],
        usesLegacyFilters: Bool
    ) -> [FacetFieldID: Set<String>] {
        usesLegacyFilters ? legacy : [:]
    }

    /// The section set this surface shows. The saved panel shows the whole list, whatever the old
    /// category was left on.
    static func category(_ legacy: PRPanelCategory, usesLegacyFilters: Bool) -> PRPanelCategory {
        usesLegacyFilters ? legacy : .all
    }
}
