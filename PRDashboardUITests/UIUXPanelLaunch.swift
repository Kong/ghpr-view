import XCTest

/// The one place the DEBUG fixture host is started and its panel opened.
///
/// Two UITest classes now need this sequence, and the cost of each copy is not cosmetic: a copy
/// that forgets `--ui-testing-uiux` never enters the host at all, and one that forgets the
/// `uiux-open-panel` press waits forever for a panel that was never opened. Both happened here.
/// `panel-search` lives in the panel's header, which every body renders, so waiting for it is a
/// statement about the panel existing rather than about which list it happens to show.
///
/// `count` is the fixture PR count the host seeds. It is a parameter rather than a constant
/// because the panel's first frame has to draw one row per PR: a case that asks for twenty is
/// running a configuration no timing budget here was calibrated on, and that difference should be
/// visible at the call site instead of buried in a launch argument.
enum UIUXPanelLaunch {
    static func open(fixture: String? = nil, count: Int = 3, centeredWindow: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-uiux", "--uiux-count=\(count)"]
        if centeredWindow { app.launchArguments.append("--uiux-smoke-host=window") }
        // Pin the language so any localized label stays the string the cases expect.
        app.launchArguments.append(contentsOf: ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"])
        if let fixture {
            app.launchEnvironment["GHPR_SAVED_VIEWS_FIXTURE"] = fixture
        }
        app.launch()
        XCTAssertTrue(app.windows["UIUX Fixtures"].waitForExistence(timeout: 8),
                      "The fixture host window must exist before anything is pressed in it")
        // The host stops at its component chooser; the panel does not exist until this is pressed.
        app.windows["UIUX Fixtures"].buttons["uiux-open-panel"].click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "panel-search").firstMatch
                        .waitForExistence(timeout: 5),
                      "The menu bar panel must be on screen before a case inspects it")
        return app
    }
}
