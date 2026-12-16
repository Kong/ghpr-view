import XCTest

/// The rail's management button opens Settings directly on Profiles → Views & Menu Bar.
final class SavedViewsWorkspaceUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testTheRailShortcutOpensSettingsOnViews() {
        let app = UIUXPanelLaunch.open(fixture: "2of1", count: 3)
        let openSettings = app.descendants(matching: .any).matching(identifier: "panel-saved-view-settings").firstMatch
        XCTAssertTrue(openSettings.waitForExistence(timeout: 10))
        XCTAssertTrue(openSettings.isHittable)
        openSettings.click()
        let settings = app.windows["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "The route opens the native Settings window")
        let sectionPicker = settings.descendants(matching: .any)
            .matching(identifier: "settings-profile-sections").firstMatch
        XCTAssertTrue(sectionPicker.waitForExistence(timeout: 10), "It should land in the Profiles workspace")
        let viewsSection = sectionPicker.radioButtons.matching(
            NSPredicate(format: "label == %@ AND value == 1", "Views & Menu Bar")
        ).firstMatch
        XCTAssertTrue(viewsSection.waitForExistence(timeout: 5),
            "The route selects Views & Menu Bar without another click")
        XCTAssertTrue(settings.descendants(matching: .any)
            .matching(identifier: "settings-view-row-builtin-authored").firstMatch
            .waitForExistence(timeout: 5))
    }
}
