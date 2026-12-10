import XCTest
@testable import PRDashboard

/// The saved panel must not inherit the legacy filters. Every case here feeds a *preset* state and
/// checks the saved path ignores it — a fresh launch has no state, so it could never show this.
final class SavedViewsPanelInputTests: XCTestCase {
    private let preset: [FacetFieldID: Set<String>] = [
        .githubLabel: ["needs-review"],
        .jiraProject: ["KAG"],
    ]

    /// Positive control: the same input through the legacy flag is *not* dropped, so a passing
    /// "ignored" assertion cannot come from the input having been empty in the first place.
    func testTheLegacyPathKeepsItsSelections() {
        XCTAssertEqual(
            SavedViewsPanelInput.selections(preset, usesLegacyFilters: true),
            preset,
            "The legacy path must still apply what the user chose there"
        )
        XCTAssertFalse(preset.isEmpty, "This case means nothing if the preset is empty")
    }

    func testTheSavedPanelAppliesNoFacetSelections() {
        XCTAssertEqual(
            SavedViewsPanelInput.selections(preset, usesLegacyFilters: false),
            [:],
            "The panel has no funnel, so it must not apply a filter it cannot show"
        )
    }

    /// Positive control for the category: the legacy path keeps the old category.
    func testTheLegacyPathKeepsItsCategory() {
        for category in [PRPanelCategory.myUnread, .reviewAttention, .mentions] {
            XCTAssertEqual(
                SavedViewsPanelInput.category(category, usesLegacyFilters: true),
                category,
                "The legacy path must still honour \(category.rawValue)"
            )
            XCTAssertNotEqual(category, .all, "This case means nothing if the category is already All")
        }
    }

    func testTheSavedPanelShowsTheWholeListWhateverTheOldCategoryWas() {
        for category in [PRPanelCategory.myUnread, .reviewAttention, .mentions, .myPRs] {
            XCTAssertEqual(
                SavedViewsPanelInput.category(category, usesLegacyFilters: false),
                .all,
                "A leftover \(category.rawValue) must not narrow a list whose bar says All"
            )
        }
    }
}
