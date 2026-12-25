import XCTest
import AppKit
import CoreGraphics

/// Runs only the isolated DEBUG host. Intent log assertions never imply a remote action occurred.
final class MacOSUIUXTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func launch(count: Int = 20, appearance: String? = nil, reduceMotion: Bool = false, extraArguments: [String] = [], environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launchArguments = ["--ui-testing-uiux", "--uiux-count=\(count)"]
        if let appearance { app.launchArguments.append("--uiux-appearance=\(appearance)") }
        if reduceMotion { app.launchArguments.append("--uiux-reduce-motion") }
        // Pin the language so translated settings labels stay the strings these tests match.
        app.launchArguments.append(contentsOf: ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"])
        app.launchArguments += extraArguments
        app.launch()
        XCTAssertTrue(app.windows["UIUX Fixtures"].waitForExistence(timeout: 8))
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func menuItem(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.menuItems.matching(identifier: id).firstMatch
    }

    private func controlValue(_ element: XCUIElement) -> String? {
        if let text = element.value as? String { return text }
        if let number = element.value as? NSNumber { return number.stringValue }
        return nil
    }

    private func selectWindow(_ app: XCUIApplication, named title: String) {
        app.menuBars.menuBarItems["Window"].click()
        let windowItem = app.menuItems[title]
        XCTAssertTrue(windowItem.waitForExistence(timeout: 3), "Missing window menu item: \(title)")
        windowItem.click()
    }

    /// `XCUIScreen.main.screenshot()` covers the main screen only, so the window has to be on the
    /// main screen. Being off it would not fail on its own: the cell coordinates and the pixels
    /// would simply describe different screens, and the margin would be invented.
    private func screenshotScale(_ app: XCUIApplication, shotWidth: Int,
                                 file: StaticString = #filePath, line: UInt = #line) -> CGFloat? {
        guard let primary = NSScreen.screens.first, primary.frame.width > 0 else {
            XCTFail("no screen to turn screenshot pixels into points", file: file, line: line)
            return nil
        }
        let window = app.windows.firstMatch.frame
        // XCUITest frames start at the top left; NSScreen measures from the bottom left.
        let probe = CGPoint(x: window.midX, y: primary.frame.maxY - window.midY)
        let onPrimary = CGRect(origin: .zero, size: primary.frame.size)
        guard onPrimary.contains(CGPoint(x: window.midX, y: window.midY)),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(probe) }) else {
            XCTFail("the window is not on the main screen, so the screenshot does not cover it",
                    file: file, line: line)
            return nil
        }
        return CGFloat(shotWidth) / screen.frame.width
    }

    /// What the eye sees: the label cluster against the edge of its cell. Measured from a real
    /// screenshot because an accessibility frame includes the badge's own padding, which is
    /// invisible, and because the alternative - recomputing the cell from a gap constant - would
    /// quietly measure the wrong rectangle after any layout change.
    ///
    /// "Content" means a pixel that differs from the cell's own background, sampled at its corners,
    /// so the same rule holds in light and dark appearance.
    private func inkMargins(_ app: XCUIApplication, category: String,
                            file: StaticString = #filePath, line: UInt = #line) -> (leading: CGFloat, trailing: CGFloat)? {
        let cell = element(app, "panel-category-cell-\(category)").frame
        guard cell.width > 1, cell.height > 1 else {
            XCTFail("cell \(category) has no frame", file: file, line: line)
            return nil
        }
        guard let shot = XCUIScreen.main.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let scale = screenshotScale(app, shotWidth: shot.width, file: file, line: line) else {
            XCTFail("no screenshot for \(category)", file: file, line: line)
            return nil
        }
        let width = shot.width
        let height = shot.height
        let firstColumn = Int(cell.minX * scale) + 2
        let lastColumn = Int(cell.maxX * scale) - 2
        let firstRow = Int(cell.midY * scale) - 10
        let lastRow = Int(cell.midY * scale) + 10
        guard firstColumn >= 0, lastColumn < width, firstRow >= 0, lastRow < height,
              firstColumn < lastColumn else {
            XCTFail("cell \(category) falls outside the screenshot; is the window on screen?", file: file, line: line)
            return nil
        }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            context.draw(shot, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        func luminance(_ offset: Int) -> Int {
            (299 * Int(pixels[offset]) + 587 * Int(pixels[offset + 1]) + 114 * Int(pixels[offset + 2])) / 1000
        }
        func saturation(_ offset: Int) -> Int {
            let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
            return max(r, max(g, b)) - min(r, min(g, b))
        }
        // Each column brings its own background: the label sits on the panel in one place and on
        // the badge's own fill in another, and the cell is a capsule whose ends round away from a
        // fixed corner sample. The median of a column ignores the glyphs in it, so it is what that
        // column's background is, whatever the appearance and whichever fill is under the label.
        var minX = Int.max
        var maxX = Int.min
        for column in firstColumn...lastColumn {
            var luminances: [Int] = []
            luminances.reserveCapacity(lastRow - firstRow + 1)
            for row in firstRow...lastRow {
                luminances.append(luminance((row * width + column) * 4))
            }
            luminances.sort()
            let background = luminances[luminances.count / 2]
            for row in firstRow...lastRow {
                let offset = (row * width + column) * 4
                guard abs(luminance(offset) - background) > 45 || saturation(offset) > 90 else { continue }
                minX = min(minX, column)
                maxX = max(maxX, column)
                break
            }
        }
        guard minX <= maxX else {
            XCTFail("no content found in \(category)", file: file, line: line)
            return nil
        }
        return (CGFloat(minX) / scale - cell.minX, cell.maxX - CGFloat(maxX) / scale)
    }

    private func assertCellInkMargins(_ app: XCUIApplication, category: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        guard let margins = inkMargins(app, category: category, file: file, line: line) else { return }
        XCTAssertGreaterThanOrEqual(margins.leading, 8, "leading margin of \(category) is \(margins.leading)pt",
                                    file: file, line: line)
        XCTAssertGreaterThanOrEqual(margins.trailing, 8, "trailing margin of \(category) is \(margins.trailing)pt",
                                    file: file, line: line)
    }

    /// Click the blank space beside a centred label cluster, inside the given cell.
    private func clickCellBlank(_ app: XCUIApplication, category: String, trailing: Bool,
                               file: StaticString = #filePath, line: UInt = #line) {
        let cell = element(app, "panel-category-cell-\(category)").frame
        let selector = element(app, "panel-category-selector")
        let frame = selector.frame
        guard cell.width > 1, frame.width > 0 else {
            return XCTFail("no frame for \(category) or the selector", file: file, line: line)
        }
        let x = trailing ? cell.maxX - 3 : cell.minX + 3
        selector.coordinate(withNormalizedOffset: CGVector(dx: (x - frame.minX) / frame.width, dy: 0.5)).click()
    }

    private func open(_ app: XCUIApplication) {
        app.windows["UIUX Fixtures"].buttons["uiux-open-panel"].click()
        XCTAssertTrue(element(app, "panel-search").waitForExistence(timeout: 5))
    }

    private func expectLog(_ app: XCUIApplication, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let log = element(app, "uiux-action-log")
        let predicate = NSPredicate { _, _ in
            log.label.contains(text) || (log.value as? String)?.contains(text) == true
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: log)], timeout: 5)
        XCTAssertEqual(result, .completed, "Expected fixture intent: \(text)", file: file, line: line)
    }

    private func logText(_ app: XCUIApplication) -> String {
        let log = element(app, "uiux-action-log")
        return (log.value as? String) ?? log.label
    }

    private func occurrences(_ app: XCUIApplication, of text: String) -> Int {
        logText(app).components(separatedBy: text).count - 1
    }

    /// Waits for the animated panel height to settle before frames are measured.
    private func waitForHeight(_ element: XCUIElement, _ height: CGFloat,
                               file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate { _, _ in abs(element.frame.height - height) <= 2 }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 5)
        XCTAssertEqual(result, .completed, "Expected height \(height), measured \(element.frame.height)",
                       file: file, line: line)
    }

    /// The hosted panel stops at the visible screen budget, so a short runner
    /// cannot reach the 680-point expanded height.
    private func waitForStableHeight(_ element: XCUIElement) -> CGFloat {
        let deadline = Date().addingTimeInterval(5)
        var last = element.frame.height
        var stableSince: Date?
        while Date() < deadline {
            let height = element.frame.height
            if abs(height - last) <= 0.5 {
                if stableSince == nil { stableSince = Date() }
                if let stableSince, Date().timeIntervalSince(stableSince) >= 0.3, height > 1 {
                    return height
                }
            } else {
                last = height
                stableSince = nil
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return element.frame.height
    }


    private func attachDemoFrame(_ stage: String, panel: XCUIElement) {
        let attachment = XCTAttachment(screenshot: panel.screenshot())
        attachment.name = "ghpr-demo-\(stage)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMergeNotificationsAndPRSubscriptionDemo() {
        let app = launch(count: 3, extraArguments: ["--uiux-merge-demo"])
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        controls.buttons["uiux-open-settings"].click()
        let settings = app.windows["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        selectSettingsPage(app, rawValue: "alerts")
        let merge = element(app, "settings-event-prMerged")
        XCTAssertTrue(merge.waitForExistence(timeout: 5))
        XCTAssertEqual(controlValue(merge), "Selected")
        attachDemoFrame("01-merge-enabled", panel: settings)
        merge.click()
        XCTAssertEqual(controlValue(merge), "Not selected")
        attachDemoFrame("02-merge-disabled", panel: settings)
        settings.buttons["Cancel"].click()

        selectWindow(app, named: "UIUX Fixtures")
        controls.buttons["uiux-open-digest"].click()
        let activity = app.windows["Activity"]
        XCTAssertTrue(activity.staticTexts["example/project#101 · pull request merged"].waitForExistence(timeout: 5))
        attachDemoFrame("03-merge-digest", panel: activity)
        selectWindow(app, named: "UIUX Fixtures")
        open(app)
        element(app, "panel-category-mentions").click()
        let subscribe = element(app, "panel-subscribe")
        XCTAssertTrue(subscribe.waitForExistence(timeout: 5))
        XCTAssertTrue(subscribe.isHittable)
        attachDemoFrame("04-menu-subscribe", panel: element(app, "uiux-panel"))
        subscribe.click()
        let field = app.textFields["activity-subscription-url"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let url = "https://github.com/example/demo/pull/42"
        let pasteboard = NSPasteboard.general
        var previousItems: [NSPasteboardItem] = []
        for item in pasteboard.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            previousItems.append(copy)
        }
        let restoredItems: [any NSPasteboardWriting] = previousItems.map { $0 as any NSPasteboardWriting }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(url, forType: .string))
        let testPasteboardChange = pasteboard.changeCount
        defer {
            if pasteboard.changeCount == testPasteboardChange {
                pasteboard.clearContents()
                if !restoredItems.isEmpty { _ = pasteboard.writeObjects(restoredItems) }
            }
        }
        element(app, "subscription-paste").click()
        XCTAssertEqual(controlValue(field), url)
        attachDemoFrame("05-subscribe-by-url", panel: element(app, "uiux-panel"))
        element(app, "subscription-form").buttons["Follow"].click()
        let result = app.staticTexts["subscription-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        attachDemoFrame("06-subscription-confirmed", panel: element(app, "uiux-panel"))
        app.buttons["Done"].click()
        let followedRow = element(app, "pr-row-42")
        XCTAssertTrue(followedRow.waitForExistence(timeout: 5), "Following must use the standard PR row")
        XCTAssertTrue(followedRow.label.contains("Demo subscription"))
        XCTAssertTrue(element(app, "pr-details-42").exists)
        XCTAssertTrue(element(app, "pr-ci-42").exists)
        XCTAssertTrue(app.staticTexts["octocat"].firstMatch.exists)
        element(app, "panel-activity").click()
        XCTAssertTrue(activity.waitForExistence(timeout: 5))
        let tracked = activity.staticTexts["example/demo#42"]
        XCTAssertTrue(tracked.waitForExistence(timeout: 5), "Following from the menu must add the exact linked PR to Activity")
        if !tracked.isHittable {
            activity.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -350)
        }
        XCTAssertTrue(tracked.isHittable)
        attachDemoFrame("07-subscription-tracked", panel: activity)

        selectWindow(app, named: "UIUX Fixtures")
        open(app)
        element(app, "panel-category-mentions").click()
        XCTAssertTrue(followedRow.waitForExistence(timeout: 5))
        followedRow.rightClick()
        let unfollow = app.menuItems["Unfollow"]
        XCTAssertTrue(unfollow.waitForExistence(timeout: 5))
        unfollow.click()
        XCTAssertTrue(followedRow.waitForNonExistence(timeout: 5))
        attachDemoFrame("08-inbox-unfollow", panel: element(app, "uiux-panel"))
    }

    func testCategorySwitchFiltersRowsAndAllRestoresGroups() {
        let app = launch(count: 20)
        defer { app.terminate() }
        open(app)
        let quota = element(app, "panel-quota")
        XCTAssertTrue(quota.waitForExistence(timeout: 5))
        XCTAssertTrue(quota.label.contains("Lowest API quota: GraphQL 4,500/5,000"))
        XCTAssertTrue(quota.label.contains("GraphQL: 4500 remaining of 5000"))
        XCTAssertTrue(quota.label.contains("REST: 4900 remaining of 5000"), "Accessible quota description retains both pools")
        XCTAssertFalse(element(app, "panel-quota-graphql").exists)
        let panel = element(app, "uiux-panel")
        attachDemoFrame("01-all", panel: panel)
        element(app, "panel-search").hover()
        let restingImage = XCTAttachment(screenshot: panel.screenshot())
        restingImage.name = "Glass resting baseline"
        restingImage.lifetime = .keepAlways
        add(restingImage)
        element(app, "panel-category-all").hover()
        XCTAssertEqual(element(app, "panel-category-all").value as? String, "Selected")
        let selectedHover = XCTAttachment(screenshot: panel.screenshot())
        selectedHover.name = "Light glass selected hover"
        selectedHover.lifetime = .keepAlways
        add(selectedHover)
        element(app, "panel-category-reviews").hover()
        XCTAssertEqual(element(app, "panel-category-all").value as? String, "Selected", "Hover must not select a category")
        XCTAssertTrue(element(app, "pr-row-1001").exists)
        let hoverImage = XCTAttachment(screenshot: panel.screenshot())
        hoverImage.name = "Glass category hover"
        hoverImage.lifetime = .keepAlways
        add(hoverImage)

        element(app, "panel-category-reviews").click()
        XCTAssertTrue(element(app, "pr-row-1002").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "pr-row-1001").waitForNonExistence(timeout: 3), "My PRs must leave the visible list in Reviews")
        attachDemoFrame("02-reviews", panel: panel)

        element(app, "panel-category-mentions").click()
        XCTAssertTrue(element(app, "pr-row-1003").waitForExistence(timeout: 5))
        let mentionedHeading = element(app, "panel-section-mentioned")
        XCTAssertTrue(mentionedHeading.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["panel-section-mentioned"].exists,
                       "Mention headings are fixed labels, not collapse buttons")
        XCTAssertFalse(app.buttons["Direct Mentions"].exists, "A mention heading must not expose a button role")
        XCTAssertTrue(element(app, "pr-row-1002").waitForNonExistence(timeout: 3))
        attachDemoFrame("03-mentions", panel: panel)

        element(app, "panel-category-myPRs").click()
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "pr-row-1002").waitForNonExistence(timeout: 3))
        attachDemoFrame("04-my-prs", panel: panel)

        element(app, "panel-category-all").click()
        XCTAssertEqual(element(app, "panel-category-all").value as? String, "Selected")
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "pr-row-1002").waitForExistence(timeout: 5))
        attachDemoFrame("05-all-restored", panel: panel)
    }

    func testThreeCharacterCountsKeepTheirCellMargins() {
        // Running in dark appearance also proves the ink measurement follows the cell's own
        // background instead of assuming dark text on a light one.
        let app = launch(appearance: "dark", extraArguments: ["--uiux-badge-overflow"])
        defer { app.terminate() }
        open(app)
        let unread = element(app, "panel-category-myUnread")
        let attention = element(app, "panel-category-reviewAttention")
        XCTAssertEqual(controlValue(unread), "110 unread review threads")
        XCTAssertEqual(controlValue(attention), "PRs needing my review: 110")
        // The value proves the count is past 99, which is the branch that renders "99+"; the cap
        // itself is pinned by the badgeCountText unit test. What matters here is that the widest
        // badge still leaves 8pt inside its cell.

        unread.click()
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        assertCellInkMargins(app, category: "myPRs")
        unread.click()
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        attention.click()
        assertCellInkMargins(app, category: "reviews")
    }

    func testCategoryBlankSpaceBesideTheCapsuleStillSelectsTheCategory() {
        let app = launch()
        defer { app.terminate() }
        open(app)
        let myPRs = element(app, "panel-category-myPRs")
        let unread = element(app, "panel-category-myUnread")
        let reviews = element(app, "panel-category-reviews")
        let attention = element(app, "panel-category-reviewAttention")
        let readPR = element(app, "pr-row-1001")

        // The full-cell click layer must not change the row, so the segments have to agree on their
        // height and on the selector's. Asserted relatively, and the message carries the number: a
        // test that pins one height would fight a later, legitimate change to it. This runs on the
        // pre-macOS-26 selection capsule too, where a centred stroke used to paint 0.375pt outside
        // the segment and made the selector measure 28.75 against 28.0 on CI.
        let heights = ["all", "myPRs", "reviews", "mentions"].map { element(app, "panel-category-cell-\($0)").frame.height }
        XCTAssertEqual(Set(heights).count, 1, "segments disagree on height: \(heights)")
        let selectorHeight = element(app, "panel-category-selector").frame.height
        XCTAssertEqual(selectorHeight, heights[0], accuracy: 0.5,
                       "selector height \(selectorHeight) does not match the \(heights[0])pt segments: something is painting outside the segment")

        for trailing in [false, true] {
            unread.click()
            XCTAssertTrue(element(app, "pr-row-1006").waitForExistence(timeout: 5))
            clickCellBlank(app, category: "myPRs", trailing: trailing)
            XCTAssertEqual(controlValue(myPRs), "Selected",
                           "The blank space beside the capsule selects My PRs (trailing: \(trailing))")
            XCTAssertTrue(readPR.waitForExistence(timeout: 5))
        }

        for trailing in [false, true] {
            attention.click()
            XCTAssertTrue(element(app, "pr-row-1012").waitForExistence(timeout: 5))
            clickCellBlank(app, category: "reviews", trailing: trailing)
            XCTAssertEqual(controlValue(reviews), "Selected",
                           "The blank space beside the capsule selects Reviews (trailing: \(trailing))")
        }

        // The same has to hold for the segments without a badge, otherwise the fix would only
        // cover the two segments the report happened to name.
        for category in ["all", "reviews", "mentions", "myPRs"] {
            for trailing in [false, true] {
                clickCellBlank(app, category: category, trailing: trailing)
                XCTAssertEqual(controlValue(element(app, "panel-category-\(category)")), "Selected",
                               "The blank space in the \(category) segment selects it (trailing: \(trailing))")
            }
        }
    }

    func testUnreadBadgeTogglesMyPRsAndUpdatesAfterMarkingRead() {
        // The pixel margin is asserted in a pinned appearance so a host in dark mode cannot change
        // what the measurement means.
        let app = launch(appearance: "light")
        defer { app.terminate() }
        open(app)
        let badge = element(app, "panel-category-myUnread")
        let myPRs = element(app, "panel-category-myPRs")
        let readPR = element(app, "pr-row-1001")
        XCTAssertEqual(controlValue(badge), "2 unread review threads")
        XCTAssertGreaterThanOrEqual(badge.frame.minX, myPRs.frame.maxX, "The badge needs its own hit region")
        attachDemoFrame("badges-all", panel: element(app, "uiux-panel"))

        badge.click()
        XCTAssertTrue(element(app, "pr-row-1006").waitForExistence(timeout: 5))
        // The filter glyph joins the badge, so the whole cluster still has to stay inside the cell.
        XCTAssertLessThanOrEqual(badge.frame.maxX, element(app, "panel-category-selector").frame.maxX)
        assertCellInkMargins(app, category: "myPRs")
        XCTAssertTrue(readPR.waitForNonExistence(timeout: 3))
        attachDemoFrame("unread-badge-selected", panel: element(app, "uiux-panel"))

        badge.click()
        XCTAssertTrue(readPR.waitForExistence(timeout: 5), "Clicking the badge again should restore My PRs")
        XCTAssertEqual(controlValue(myPRs), "Selected")
        attachDemoFrame("badges-my-prs", panel: element(app, "uiux-panel"))

        badge.click()
        for id in [1006, 1011] {
            let row = element(app, "pr-row-\(id)")
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.rightClick()
            app.menuItems["Mark as Read"].click()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        }
        XCTAssertEqual(controlValue(badge), "0 unread review threads")
        XCTAssertTrue(app.staticTexts["No unread PR comments"].exists)
        myPRs.click()
        XCTAssertTrue(readPR.waitForExistence(timeout: 5))
    }

    func testReviewAttentionBadgeTogglesReviewsByMouse() {
        let app = launch(appearance: "light")
        defer { app.terminate() }
        open(app)
        let badge = element(app, "panel-category-reviewAttention")
        let reviews = element(app, "panel-category-reviews")
        XCTAssertEqual(controlValue(badge), "PRs needing my review: 2")
        XCTAssertGreaterThanOrEqual(badge.frame.minX, reviews.frame.maxX, "The Reviews badge needs its own hit region")

        badge.click()
        XCTAssertTrue(element(app, "pr-row-1002").waitForExistence(timeout: 5), "The pending request should appear")
        XCTAssertLessThanOrEqual(badge.frame.maxX, element(app, "panel-category-selector").frame.maxX)
        assertCellInkMargins(app, category: "reviews")
        XCTAssertTrue(element(app, "pr-row-1012").exists, "The changed PR should appear")
        XCTAssertTrue(element(app, "pr-row-1007").waitForNonExistence(timeout: 3), "An already reviewed PR should be hidden")
        attachDemoFrame("review-attention-selected", panel: element(app, "uiux-panel"))

        badge.click()
        XCTAssertEqual(controlValue(reviews), "Selected")
        attachDemoFrame("badges-reviews", panel: element(app, "uiux-panel"))
        XCTAssertTrue(element(app, "pr-row-1007").waitForExistence(timeout: 5), "The full Reviews list should return")
    }

    func testSectionCollapseCommitsOnOneClickAndStaysScopedToAll() {
        let app = launch(count: 20)
        defer { app.terminate() }
        open(app)
        let panel = element(app, "uiux-panel")
        let authoredHeader = element(app, "panel-section-authored")
        let authoredRow = element(app, "pr-row-1006")
        XCTAssertTrue(authoredHeader.waitForExistence(timeout: 5))
        XCTAssertTrue(authoredRow.waitForExistence(timeout: 5))
        XCTAssertEqual(authoredHeader.value as? String, "Expanded")

        authoredHeader.click()
        XCTAssertTrue(authoredRow.waitForNonExistence(timeout: 5),
                      "One header click must collapse the section without another input")
        XCTAssertEqual(authoredHeader.value as? String, "Collapsed")
        XCTAssertTrue(element(app, "pr-row-1002").exists, "Other All sections stay visible")

        authoredHeader.click()
        XCTAssertTrue(authoredRow.waitForExistence(timeout: 5), "A second click restores the rows")
        XCTAssertEqual(authoredHeader.value as? String, "Expanded")

        authoredHeader.click()
        XCTAssertTrue(authoredRow.waitForNonExistence(timeout: 5))

        // A scoped tab is independent of All's remembered collapse.
        element(app, "panel-category-myPRs").click()
        XCTAssertTrue(authoredRow.waitForExistence(timeout: 5), "My PRs keeps its rows visible")
        XCTAssertTrue(element(app, "panel-section-authored").waitForNonExistence(timeout: 3),
                      "My PRs must not repeat its section title")
        authoredRow.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.1)).click()
        expectLog(app, "openPR(1006)")

        element(app, "panel-category-reviews").click()
        XCTAssertTrue(element(app, "pr-row-1002").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "panel-section-reviewRequests").waitForNonExistence(timeout: 3),
                      "Reviews must not repeat its section title")

        element(app, "panel-category-all").click()
        XCTAssertTrue(authoredRow.waitForNonExistence(timeout: 5), "All keeps the collapsed section after tab switches")
        XCTAssertEqual(element(app, "panel-section-authored").value as? String, "Collapsed")
        let collapsed = XCTAttachment(screenshot: panel.screenshot())
        collapsed.name = "All with collapsed authored section"
        collapsed.lifetime = .keepAlways
        add(collapsed)
    }

    func testMentionsKeepsFixedSeparateHeadings() {
        let app = launch(count: 20)
        defer { app.terminate() }
        open(app)
        // Narrow both mention roles to a few rows so both fixed headings and a
        // direct-mention row are visible together.
        element(app, "panel-category-mentions").click()
        app.typeKey("f", modifierFlags: .command)
        app.typeText("example/project")
        let panel = element(app, "uiux-panel")
        let mentionedHeading = element(app, "panel-section-mentioned")
        let directHeading = element(app, "panel-section-directMentions")
        XCTAssertTrue(mentionedHeading.waitForExistence(timeout: 5))
        XCTAssertTrue(directHeading.waitForExistence(timeout: 5))
        XCTAssertNotEqual(mentionedHeading.frame.minY, directHeading.frame.minY,
                          "Mention roles keep separate fixed headings")
        XCTAssertFalse(app.buttons["panel-section-mentioned"].exists,
                       "Mention headings are fixed labels, not collapse buttons")
        XCTAssertFalse(app.buttons["panel-section-directMentions"].exists)
        let directRow = element(app, "pr-row-1004")
        XCTAssertTrue(directRow.waitForExistence(timeout: 5))
        directHeading.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(directRow.exists, "A fixed mention heading cannot collapse its rows")
        let mentions = XCTAttachment(screenshot: panel.screenshot())
        mentions.name = "Mentions fixed headings"
        mentions.lifetime = .keepAlways
        add(mentions)
    }
    func testCachedPanelRendersInNativePopover() {
        let app = launch(count: 3, appearance: "dark")
        defer { app.terminate() }
        open(app)
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        let panel = element(app, "uiux-panel")
        XCTAssertEqual(panel.frame.width, 400, accuracy: 2)
        XCTAssertEqual(panel.frame.height, 500, accuracy: 2)
        let attachment = XCTAttachment(screenshot: panel.screenshot())
        attachment.name = "Dark glass resting foreground"
        attachment.lifetime = .keepAlways
        add(attachment)
        for id in ["panel-category-all", "panel-category-reviews", "panel-filter", "panel-refresh"] {
            element(app, id).hover()
            let hover = XCTAttachment(screenshot: panel.screenshot())
            hover.name = "Dark glass hover \(id)"
            hover.lifetime = .keepAlways
            add(hover)
        }
        element(app, "panel-category-reviews").press(forDuration: 0.2)
        XCTAssertEqual(element(app, "panel-category-reviews").value as? String, "Selected")
        XCTAssertTrue(element(app, "pr-row-1002").waitForExistence(timeout: 3))
        element(app, "panel-search").hover()
        let selected = XCTAttachment(screenshot: panel.screenshot())
        selected.name = "Dark glass selected foreground"
        selected.lifetime = .keepAlways
        add(selected)
    }

    func testKeyboardSearchRefreshAndEscapeSequence() {
        let app = launch(count: 3)
        defer { app.terminate() }
        open(app)
        app.typeKey("f", modifierFlags: .command)
        app.typeText("jira:DEMO-42")
        XCTAssertEqual(element(app, "panel-search").value as? String, "jira:DEMO-42")
        app.typeKey("r", modifierFlags: .command)
        XCTAssertEqual(element(app, "panel-search").value as? String, "jira:DEMO-42", "Refresh must preserve the query")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(element(app, "panel-search").value as? String, "")
        XCTAssertTrue(element(app, "uiux-panel").exists, "First Escape clears only the query")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertFalse(element(app, "uiux-panel").exists, "Next Escape closes the panel")
    }

    func testSearchReturnDoesNotOpenPRAndListReturnDoes() {
        let app = launch(count: 3)
        defer { app.terminate() }
        open(app)
        app.typeKey("f", modifierFlags: .command)
        app.typeText("DEMO-42")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertFalse(element(app, "uiux-action-log").label.contains("openPR("))
        app.typeKey(.escape, modifierFlags: [])
        // Tab leaves the native field editor; Down transfers navigation to the list.
        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        expectLog(app, "openPR(")
    }

    func testPRJiraAndFocusedDetailsAreSeparateTargets() {
        let app = launch(count: 3)
        defer { app.terminate() }
        open(app)
        element(app, "pr-jira-1001").click()
        expectLog(app, "openJira(1001)")
        XCTAssertFalse(element(app, "uiux-action-log").label.contains("openPR("))
        element(app, "pr-details-1001").click()
        // Focused details must accept Escape and return to the shared row.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element(app, "pr-row-1001").exists)
        XCTAssertFalse(element(app, "uiux-action-log").label.contains("openPR("))
        element(app, "pr-row-1001").coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.1)).click()
        expectLog(app, "openPR(1001)")
    }

    func testNoResultAndErrorRecoverWithoutLosingQuery() {
        let app = launch(count: 3)
        defer { app.terminate() }
        open(app)
        app.typeKey("f", modifierFlags: .command)
        app.typeText("uiux-no-result-6e99704d")
        XCTAssertFalse(element(app, "pr-row-1001").exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        app.windows["UIUX Fixtures"].buttons["uiux-scenario-Offline"].click()
        open(app)
        XCTAssertTrue(element(app, "pr-row-1001").exists, "Offline keeps cached data")
        app.typeKey(.escape, modifierFlags: [])
        app.windows["UIUX Fixtures"].buttons["uiux-scenario-Recover"].click()
        open(app)
        XCTAssertTrue(element(app, "pr-row-1001").exists)
    }

    func testPressRaceKeepsOriginalIDAndChildDoesNotOpenPR() {
        let app = launch(count: 20)
        defer { app.terminate() }
        app.windows["UIUX Fixtures"].buttons["uiux-arm-press"].click()
        open(app)
        let jira = element(app, "pr-jira-1001")
        XCTAssertTrue(jira.waitForExistence(timeout: 5))
        jira.press(forDuration: 0.2)
        expectLog(app, "during mouseDown")
        expectLog(app, "openJira(1001)")
        XCTAssertFalse(element(app, "uiux-action-log").label.contains("openPR("))
    }

    func testMenuRaceRejectsOldRevisionAndPreservesMenu() {
        let app = launch(count: 20)
        defer { app.terminate() }
        app.windows["UIUX Fixtures"].buttons["uiux-arm-menu"].click()
        open(app)
        element(app, "pr-row-1001").rightClick()
        // A real NSMenu begin notification injects the update, with no timer.
        let copy = app.menuItems["Copy URL"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "Background publication must preserve an open menu")
        let pin = app.menuItems["Unpin"]
        XCTAssertTrue(pin.exists)
        pin.click()
        expectLog(app, "during menuBegin")
        expectLog(app, "PR changed. Reopen the menu and try again.")
    }

    func testPinRetainsRowAndVisibleAnchor() {
        let app = launch(count: 20)
        defer { app.terminate() }
        open(app)
        let row = element(app, "pr-row-1001")
        let before = row.frame
        row.rightClick()
        app.menuItems["Unpin"].click()
        expectLog(app, "togglePin(1001)")
        XCTAssertTrue(row.exists)
        XCTAssertEqual(row.frame.minY, before.minY, accuracy: 2, "Pin mutation preserves the first visible anchor")
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        expectLog(app, "openPR(")
    }

    func testRemovalDuringPressCannotOpenNeighbor() {
        let app = launch(count: 20)
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        element(app, "uiux-race-update").click()
        app.menuItems["Remove target"].click()
        controls.buttons["uiux-arm-press"].click()
        open(app)
        element(app, "pr-row-1001").press(forDuration: 0.2)
        expectLog(app, "removed target PR 1001")
        let logElement = element(app, "uiux-action-log")
        let log = (logElement.value as? String) ?? logElement.label
        let successfulOpens = log.components(separatedBy: "\n").filter {
            $0.contains("openPR(") && !$0.contains("rejected")
        }
        XCTAssertTrue(successfulOpens.isEmpty, "A removed pressed slot cannot activate a neighboring PR; rejected intents are allowed")
    }

    func testFilterFirstClickRevealsContentAndPreservesListViewport() {
        let app = launch(count: 20)
        defer { app.terminate() }
        open(app)
        let panel = element(app, "uiux-panel")
        let list = element(app, "panel-pr-list")
        let filter = element(app, "panel-filter")
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        waitForHeight(panel, 500)
        XCTAssertEqual(panel.frame.width, 400, accuracy: 2)
        XCTAssertEqual(filter.value as? String, "Collapsed")
        XCTAssertFalse(element(app, "panel-facet-panel").exists)

        let firstRow = element(app, "pr-row-1001")
        XCTAssertTrue(firstRow.waitForExistence(timeout: 5))
        let footer = element(app, "panel-quota")
        XCTAssertTrue(footer.waitForExistence(timeout: 5))
        XCTAssertTrue(footer.isHittable, "The footer starts inside the popover")
        let rowIDBefore = firstRow.identifier
        let listHeightBefore = list.frame.height
        let rowOffsetBefore = firstRow.frame.minY - list.frame.minY
        let topBefore = panel.frame.minY
        let footerBefore = footer.frame.minY

        filter.click()
        let facet = element(app, "panel-facet-panel")
        XCTAssertTrue(facet.waitForExistence(timeout: 5), "One click alone must reveal the filter section")
        // The facet panel's own presets: labelled "Filter Preset" so it cannot be confused with the
        // separate Saved Views layer the menu bar entry now carries.
        let saveView = app.buttons["Save Preset"]
        XCTAssertTrue(saveView.waitForExistence(timeout: 5), "The revealed section must be the real filter panel")
        let clickable = NSPredicate { _, _ in saveView.isHittable }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: clickable, object: nil)], timeout: 5), .completed,
                       "Revealed filters must accept clicks without a tab switch")
        XCTAssertEqual(filter.value as? String, "Expanded")

        let expanded = waitForStableHeight(panel)
        let growth = expanded - 500
        XCTAssertGreaterThan(growth, 0, "The host must grow when the screen has room below the collapsed panel")
        XCTAssertLessThanOrEqual(growth, 180.5, "Growth cannot exceed the filter section")
        XCTAssertLessThanOrEqual(expanded, 682, "The expanded panel never exceeds 680")
        let listShrink = 180 - growth
        XCTAssertEqual(list.frame.height, listHeightBefore - listShrink, accuracy: 2,
                       "Only a short screen may compress the list, and only by the growth the screen refused")
        XCTAssertEqual(firstRow.frame.minY - list.frame.minY, rowOffsetBefore, accuracy: 2,
                       "The list must keep its scroll position")
        XCTAssertEqual(panel.frame.minY, topBefore, accuracy: 2, "Only the bottom edge may move")
        XCTAssertEqual(footer.frame.minY - footerBefore, growth, accuracy: 2, "The footer moves down by the actual growth")
        XCTAssertTrue(footer.isHittable, "The host window must grow, or the footer would be clipped")
        XCTAssertEqual(element(app, "pr-row-1001").identifier, rowIDBefore)
        XCTAssertEqual(element(app, "panel-category-all").value as? String, "Selected")

        filter.click()
        XCTAssertTrue(facet.waitForNonExistence(timeout: 5), "The second click must remove the filter section")
        XCTAssertEqual(filter.value as? String, "Collapsed")
        waitForHeight(panel, 500)
        XCTAssertEqual(list.frame.height, listHeightBefore, accuracy: 2)
        XCTAssertEqual(firstRow.frame.minY - list.frame.minY, rowOffsetBefore, accuracy: 2)
        XCTAssertEqual(footer.frame.minY, footerBefore, accuracy: 2)
        XCTAssertEqual(panel.frame.minY, topBefore, accuracy: 2)

        filter.click()
        XCTAssertTrue(facet.waitForExistence(timeout: 5))
        XCTAssertEqual(waitForStableHeight(panel), expanded, accuracy: 2)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        open(app)
        XCTAssertTrue(element(app, "panel-facet-panel").waitForExistence(timeout: 5),
                      "Reopening must keep the expanded filters without a tab switch")
        XCTAssertEqual(element(app, "panel-filter").value as? String, "Expanded")
        XCTAssertEqual(waitForStableHeight(element(app, "uiux-panel")), expanded, accuracy: 2)
    }

    func testRefreshClickAndShortcutShowBusyStateAndRecover() {
        let app = launch(count: 20)
        defer { app.terminate() }
        open(app)
        let refresh = element(app, "panel-refresh")
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        XCTAssertEqual(refresh.value as? String, "Ready")
        XCTAssertTrue(refresh.isEnabled)
        app.typeKey("f", modifierFlags: .command)
        app.typeText("jira:DEMO-42")
        XCTAssertTrue(element(app, "pr-row-1001").waitForExistence(timeout: 5))
        let before = occurrences(app, of: "scenario Refresh")

        refresh.click()
        expectLog(app, "scenario Refresh")
        XCTAssertEqual(occurrences(app, of: "scenario Refresh"), before + 1,
                       "One click must produce exactly one refresh")
        XCTAssertEqual(refresh.value as? String, "Refreshing")
        XCTAssertFalse(refresh.isEnabled, "The control stays disabled while the request is busy")
        XCTAssertEqual(element(app, "panel-search").value as? String, "jira:DEMO-42")
        XCTAssertEqual(element(app, "panel-category-all").value as? String, "Selected")
        XCTAssertTrue(element(app, "pr-row-1001").exists, "Refreshing keeps the rows that were already visible")

        // First Escape clears the query, the next closes the panel.
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element(app, "uiux-panel").waitForNonExistence(timeout: 5))
        app.windows["UIUX Fixtures"].buttons["uiux-scenario-Recover"].click()
        open(app)
        let reopened = element(app, "panel-refresh")
        XCTAssertTrue(reopened.waitForExistence(timeout: 5))
        let ready = NSPredicate { _, _ in (reopened.value as? String) == "Ready" }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 5), .completed,
                       "Recovered data must re-enable the control")
        XCTAssertTrue(reopened.isEnabled)

        let afterRecover = occurrences(app, of: "scenario Refresh")
        app.typeKey("r", modifierFlags: .command)
        let shortcut = NSPredicate { _, _ in self.occurrences(app, of: "scenario Refresh") == afterRecover + 1 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: shortcut, object: nil)], timeout: 5), .completed,
                       "Cmd-R must produce exactly one refresh")
    }

    func testFilterAndRefreshRespectReducedMotion() {
        let app = launch(count: 20, reduceMotion: true)
        defer { app.terminate() }
        open(app)
        let panel = element(app, "uiux-panel")
        let filter = element(app, "panel-filter")
        waitForHeight(panel, 500)
        XCTAssertEqual(filter.value as? String, "Collapsed")

        filter.click()
        let facet = element(app, "panel-facet-panel")
        XCTAssertTrue(facet.waitForExistence(timeout: 5))
        let immediate = panel.frame.height
        let settled = waitForStableHeight(panel)
        XCTAssertEqual(immediate, settled, accuracy: 2, "Reduced motion applies the final layout")
        XCTAssertGreaterThan(settled, 502, "The final layout must include the opened filters")
        XCTAssertLessThanOrEqual(settled, 682, "The final layout stays within 680 or the screen budget")

        filter.click()
        XCTAssertTrue(facet.waitForNonExistence(timeout: 5))
        XCTAssertEqual(panel.frame.height, 500, accuracy: 2)

        element(app, "panel-refresh").click()
        expectLog(app, "scenario Refresh")
        XCTAssertEqual(element(app, "panel-refresh").value as? String, "Refreshing")
        XCTAssertFalse(element(app, "panel-refresh").isEnabled)
    }

    private func selectSettingsPage(_ app: XCUIApplication, rawValue: String) {
        let sidebar = element(app, "settings-sidebar")
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5), "Settings navigation stays visible")
        let page = element(app, "settings-page-\(rawValue)")
        XCTAssertTrue(page.waitForExistence(timeout: 3), "Missing settings page: \(rawValue)")
        // click() first scrolls the enclosing ScrollView, which has no hit point on
        // macOS 26, so it aborts before synthesizing. The row center still selects.
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    }

    /// A directory of its own, so a Save here never touches the human's profiles.json.
    private func profilesDirectory(_ name: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-profiles-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func profileDocument(at url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func view(_ id: String, in document: [String: Any]) throws -> [String: Any] {
        let profiles = try XCTUnwrap(document["profiles"] as? [[String: Any]])
        let profile = try XCTUnwrap(profiles.first { $0["id"] as? String == "personal-default" })
        let views = try XCTUnwrap(profile["views"] as? [[String: Any]])
        return try XCTUnwrap(views.first { $0["id"] as? String == id })
    }

    private func selectProfileSection(_ app: XCUIApplication, title: String) {
        let picker = element(app, "settings-profile-sections")
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "The Profiles workspace exposes its sections")
        let segment = picker.radioButtons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(segment.waitForExistence(timeout: 5), "Missing Profiles section: \(title)")
        if selectedSegment(of: picker) != title {
            segment.click()
        }
    }

    /// The built-in row both tests drive. Pinning anything else would let an
    /// unrelated view satisfy a global "is anything pinned" check.
    /// The label of the segment a segmented picker has selected.
    ///
    /// The segments of an `NSSegmentedControl` do not report `isSelected` under XCUITest — it
    /// stays false on every one of them — but the selected segment's `value` is 1 and the
    /// others are 0, which is the only signal this control offers.
    private func waitForSelectedSegment(of picker: XCUIElement, toBe expected: String,
                                       timeout: TimeInterval = 5) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var current = selectedSegment(of: picker)
        while current != expected, Date() < deadline {
            usleep(100_000)
            current = selectedSegment(of: picker)
        }
        return current
    }

    private func selectedSegment(of picker: XCUIElement) -> String? {
        picker.radioButtons.allElementsBoundByIndex.first {
            ($0.value as? NSNumber)?.intValue == 1 || ($0.value as? Int) == 1
        }?.label
    }

    /// The shortcut a row currently shows, read from the label the page draws next to it.
    private func shortcutLabel(in row: XCUIElement, id: String) -> String? {
        let shortcut = row.descendants(matching: .any)
            .matching(identifier: "settings-view-shortcut-\(id)").firstMatch
        guard shortcut.waitForExistence(timeout: 5) else { return nil }
        return shortcut.staticTexts.firstMatch.exists
            ? shortcut.staticTexts.firstMatch.label
            : (controlValue(shortcut) ?? shortcut.label)
    }

    private static let authoredRow = "settings-view-row-builtin-authored"

    /// The pin control inside one row, plus the label it will carry once clicked.
    private func openViewsPage(_ app: XCUIApplication) {
        app.windows["UIUX Fixtures"].buttons["uiux-open-settings"].click()
        XCTAssertTrue(app.windows["Settings"].waitForExistence(timeout: 5))
        selectSettingsPage(app, rawValue: "profiles")
        selectProfileSection(app, title: "Views & Menu Bar")
        XCTAssertTrue(element(app, Self.authoredRow).waitForExistence(timeout: 5))
    }

    /// Opens the Views Library's New View menu and picks one of its two entries.
    private func openNewView(_ app: XCUIApplication, identifier: String) {
        let menu = element(app, "settings-views-new-menu")
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "The Views Library offers New View…")
        menu.click()
        let item = app.menuItems.matching(identifier: identifier).firstMatch
        if item.waitForExistence(timeout: 2) {
            item.click()
            return
        }
        let direct = element(app, identifier)
        XCTAssertTrue(direct.waitForExistence(timeout: 2), "Missing New View entry: \(identifier)")
        direct.click()
    }

    /// The pin control inside one row, plus the label it will carry once clicked.
    private func pinToggle(in row: XCUIElement) -> (control: XCUIElement, afterClick: String) {
        let pin = row.buttons["Pin"].firstMatch
        if pin.exists { return (pin, "Unpin") }
        let unpin = row.buttons["Unpin"].firstMatch
        XCTAssertTrue(unpin.waitForExistence(timeout: 3), "A view row offers a pin toggle")
        return (unpin, "Pin")
    }

    /// The scrolling form that holds the open editor. `scrollViews.firstMatch` is the Settings
    /// sidebar, whose frame is what a manual scroll then moves — the editor stays where it was.
    private func editorForm(_ app: XCUIApplication) -> XCUIElement {
        let containing = app.scrollViews
            .containing(.any, identifier: "settings-view-editor-name").firstMatch
        if containing.exists { return containing }
        return app.scrollViews.element(boundBy: max(app.scrollViews.count - 1, 0))
    }

    /// Scrolls the form until `element` can receive a click. A click synthesized at the frame of
    /// an element scrolled out of view lands on whatever is on screen at those coordinates.
    @discardableResult
    private func scrollIntoView(_ element: XCUIElement, in form: XCUIElement,
                                attempts: Int = 6) -> Bool {
        for _ in 0..<attempts where !element.isHittable {
            form.scroll(byDeltaX: 0, deltaY: -250)
        }
        return element.isHittable
    }

    /// Save writes the Views page's draft to the profiles directory the test handed the app.
    func testViewsSaveWritesTheDraftToItsOwnDirectory() throws {
        let dir = try profilesDirectory("save")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")

        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        openViewsPage(app)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
            "The directory starts empty, so an unedited page has written nothing")

        // Edit before saving, otherwise a store that just rewrites the built-in
        // defaults would pass this test.
        let row = element(app, Self.authoredRow)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "The authored built-in row is listed")
        let toggle = pinToggle(in: row)
        toggle.control.click()
        XCTAssertTrue(row.buttons[toggle.afterClick].firstMatch.waitForExistence(timeout: 3),
            "The row must flip to the other pin state before saving")
        // Which state the flip leaves the row in depends on the built-in's default, so the file
        // has to carry the state the page now shows, not a fixed value: asserting a constant
        // would test the default rather than the draft.
        let pinnedAfterFlip = toggle.afterClick == "Unpin"

        element(app, "settings-window-save").click()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
            "Save must write profiles.json into the directory the app was given")

        let document = try profileDocument(at: file)
        let saved = try view("builtin-authored", in: document)
        XCTAssertEqual((saved["display"] as? [String: Any])?["pinToMenuBar"] as? Bool, pinnedAfterFlip,
            "Save must persist the pin state this row's draft ended in")
    }

    func testViewsTabAsksBeforeDiscardAndWindowSaveWritesTheViewsDraft() throws {
        let dir = try profilesDirectory("leave-and-save")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")
        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        openViewsPage(app)

        let row = element(app, Self.authoredRow)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let first = pinToggle(in: row)
        let expectedPin = first.afterClick == "Unpin"
        first.control.click()
        XCTAssertTrue(row.buttons[first.afterClick].waitForExistence(timeout: 3))

        selectSettingsPage(app, rawValue: "general")
        let discard = app.windows["Settings"].buttons["Discard Changes"].firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 5), "A dirty Views draft must ask before leaving")
        discard.click()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Discard must not write Views")
        selectSettingsPage(app, rawValue: "profiles")
        selectProfileSection(app, title: "Views & Menu Bar")
        let second = pinToggle(in: row)
        XCTAssertEqual(second.afterClick, first.afterClick, "The discarded edit must not come back")
        second.control.click()
        XCTAssertTrue(row.buttons[second.afterClick].waitForExistence(timeout: 3))

        let windowSave = element(app, "settings-window-save")
        XCTAssertTrue(windowSave.waitForExistence(timeout: 5))
        windowSave.click()
        let saved = try view("builtin-authored", in: profileDocument(at: file))
        XCTAssertEqual((saved["display"] as? [String: Any])?["pinToMenuBar"] as? Bool, expectedPin)
    }

    /// Cancel keeps the stored file and puts the same row back the way it was.
    func testViewsCancelKeepsTheStoredFileAndTheOldOrder() throws {
        let dir = try profilesDirectory("cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")

        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        openViewsPage(app)
        let row = element(app, Self.authoredRow)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "The authored built-in row is listed")

        // Save once so the file exists and Cancel has something to leave alone.
        let first = pinToggle(in: row)
        first.control.click()
        XCTAssertTrue(row.buttons[first.afterClick].firstMatch.waitForExistence(timeout: 3))
        element(app, "settings-window-save").click()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let saved = try Data(contentsOf: file)

        // Edit again, then cancel: the row must come back and the file stay put.
        openViewsPage(app)
        let second = pinToggle(in: row)
        second.control.click()
        XCTAssertTrue(row.buttons[second.afterClick].firstMatch.waitForExistence(timeout: 3))
        app.windows["Settings"].buttons["Cancel"].click()
        let discard = app.windows["Settings"].buttons["Discard Changes"].firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 5), "Window Cancel asks before dropping the edit")
        discard.click()
        XCTAssertTrue(app.windows["Settings"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: file), saved,
            "Cancel must not write the store")
        openViewsPage(app)
        let reopenedRow = element(app, Self.authoredRow)
        XCTAssertTrue(reopenedRow.buttons[first.afterClick].firstMatch.waitForExistence(timeout: 5),
            "Discard must restore the last saved pin state")
    }

    /// A restart with the same directory keeps the saved pin order and its shortcut.
    func testViewsKeepThePinOrderAcrossARestart() throws {
        let dir = try profilesDirectory("restart")
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        openViewsPage(first)
        let row = element(first, Self.authoredRow)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        // Authored is pinned by default, so unpinning it is a real change, which the page
        // needs before Save writes anything. Review Requested keeps its pin, so this test
        // also covers the shortcut a *pinned* row carries on both sides of the restart.
        let toggle = pinToggle(in: row)
        toggle.control.click()
        XCTAssertTrue(row.buttons[toggle.afterClick].firstMatch.waitForExistence(timeout: 3))
        let unpinnedShortcut = row.descendants(matching: .any)
            .matching(identifier: "settings-view-shortcut-builtin-authored").firstMatch
        XCTAssertFalse(unpinnedShortcut.exists, "An unpinned view carries no shortcut")

        let pinnedRow = element(first, "settings-view-row-builtin-review-requested")
        XCTAssertTrue(pinnedRow.waitForExistence(timeout: 5))
        let shortcutBefore = shortcutLabel(in: pinnedRow, id: "builtin-review-requested")
        XCTAssertNotNil(shortcutBefore, "A pinned row shows the shortcut it holds in the bar")
        // `All` holds the first slot for good, so no view is at ⌘1.
        XCTAssertNotEqual(shortcutBefore, "\u{2318}1", "All keeps ⌘1")

        element(first, "settings-window-save").click()
        // Separate the write from the reload: if the unpin never reached the file, a restart that
        // shows Unpin again is not evidence about what a restart reads.
        let file = dir.appendingPathComponent("profiles.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
            "Save has to write the profiles file before the restart can be judged")
        let savedView = try view("builtin-authored", in: profileDocument(at: file))
        XCTAssertEqual((savedView["display"] as? [String: Any])?["pinToMenuBar"] as? Bool, false,
            "The unpin has to be on disk before the restart")
        first.terminate()

        let second = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { second.terminate() }
        openViewsPage(second)
        let reopened = element(second, Self.authoredRow)
        XCTAssertTrue(reopened.waitForExistence(timeout: 5))
        XCTAssertTrue(reopened.buttons[toggle.afterClick].firstMatch.waitForExistence(timeout: 5),
            "The saved pin state survives a restart: the row offers \(toggle.afterClick) again")
        let reopenedPinnedRow = element(second, "settings-view-row-builtin-review-requested")
        XCTAssertTrue(reopenedPinnedRow.waitForExistence(timeout: 5))
        XCTAssertEqual(shortcutLabel(in: reopenedPinnedRow, id: "builtin-review-requested"), shortcutBefore,
            "The pinned view keeps the same shortcut position across a restart")
    }


    /// Saving a draft whose revision is behind the file is refused and the file keeps
    /// the other writer's bytes. Editing first matters twice: Save is disabled on an
    /// unedited page, and the refusal needs a draft that would otherwise be accepted.
    func testViewsRefuseADraftTheFileHasOvertaken() throws {
        let dir = try profilesDirectory("stale")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")

        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        openViewsPage(app)
        let row = element(app, Self.authoredRow)
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        // 1. Create a profiles file through the window's Save.
        let first = pinToggle(in: row)
        first.control.click()
        XCTAssertTrue(row.buttons[first.afterClick].firstMatch.waitForExistence(timeout: 3))
        element(app, "settings-window-save").click()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
            "An edited page writes the file")
        let before = try Data(contentsOf: file)

        // 2. Reopen, edit, then let another writer reorder this profile's views while the
        //    workspace holds its draft.
        openViewsPage(app)
        let reopenedRow = element(app, Self.authoredRow)
        XCTAssertTrue(reopenedRow.waitForExistence(timeout: 5))
        let second = pinToggle(in: reopenedRow)
        second.control.click()
        XCTAssertTrue(reopenedRow.buttons[second.afterClick].firstMatch.waitForExistence(timeout: 3))

        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: before) as? [String: Any])
        var profiles = try XCTUnwrap(document["profiles"] as? [[String: Any]])
        let profileIndex = try XCTUnwrap(profiles.firstIndex { $0["id"] as? String == "personal-default" })
        var profile = try XCTUnwrap(profiles[profileIndex] as? [String: Any])
        let views = try XCTUnwrap(profile["views"] as? [[String: Any]])
        XCTAssertGreaterThan(views.count, 1, "The swap below needs at least two views")
        let orderBefore = views.compactMap { $0["id"] as? String }
        var swapped = views
        swapped.swapAt(0, 1)
        profile["views"] = swapped
        profiles[profileIndex] = profile
        document["profiles"] = profiles
        let overtaken = try JSONSerialization.data(withJSONObject: document)
        try overtaken.write(to: file)
        let rewritten = try XCTUnwrap(JSONSerialization.jsonObject(with: overtaken) as? [String: Any])
        let rewrittenProfiles = try XCTUnwrap(rewritten["profiles"] as? [[String: Any]])
        let rewrittenProfile = try XCTUnwrap(rewrittenProfiles.first { $0["id"] as? String == "personal-default" })
        let orderAfter = (rewrittenProfile["views"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(orderAfter.prefix(2).reversed(), Array(orderBefore.prefix(2)),
            "The premise is that the other writer really reordered the views")

        // 3. The window Save must refuse the now-overtaken draft.
        let saveButton = element(app, "settings-window-save")
        saveButton.click()

        // Bytes first: this line alone separates "refused but unlabelled" from
        // "the save overwrote the other writer", and only the first is about wording.
        let afterSave = try Data(contentsOf: file)
        // Labels come back empty for these rows, so the page names the message.
        let refusal = element(app, "settings-profile-workspace-message")
        XCTAssertEqual(afterSave, overtaken,
            "A refused save must leave the other writer's bytes alone")
        XCTAssertTrue(refusal.waitForExistence(timeout: 5),
            "The page must say the draft is stale")
    }

    /// A valid custom view is created first. Clearing its name is refused, and the file
    /// remains unchanged when the window's unified Save reaches the open row editor.
    func testViewsRefuseACustomViewWithNoName() throws {
        let dir = try profilesDirectory("invalid")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")

        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        openViewsPage(app)

        openNewView(app, identifier: "settings-views-new-search")
        let editorName = element(app, "settings-view-editor-name")
        XCTAssertTrue(editorName.waitForExistence(timeout: 5))
        editorName.click()
        editorName.typeText("Settings test search")
        let query = element(app, "settings-view-editor-query")
        query.click()
        query.typeText("is:open")
        element(app, "settings-view-editor-commit").click()
        XCTAssertFalse(element(app, "settings-view-editor-name").waitForExistence(timeout: 2))
        element(app, "settings-window-save").click()
        let seeded = try Data(contentsOf: file)

        openViewsPage(app)
        let row = element(app, "settings-view-row-settings-test-search")
        XCTAssertTrue(row.waitForExistence(timeout: 5), "The seeded custom view is listed")

        let nameField = row.textFields.firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 3), "A custom view offers its name")
        nameField.click()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeKey(.delete, modifierFlags: [])

        element(app, "settings-window-save").click()
        XCTAssertEqual(try Data(contentsOf: file), seeded,
            "A refused draft must leave the file alone")
        XCTAssertTrue(element(app, "settings-profile-workspace-message").waitForExistence(timeout: 5),
            "The Profiles workspace must say why the draft was refused")
    }

    /// The editor previews through the app's own evaluation path, and shows three of the
    /// five rows it fetched while stating the real total.
    func testViewsEditorPreviewsThreeOfFiveFetchedRows() throws {
        let dir = try profilesDirectory("preview")
        defer { try? FileManager.default.removeItem(at: dir) }

        let app = launch(count: 3, environment: [
            "GHPR_PROFILES_DIR": dir.path,
            "GHPR_VIEWS_PREVIEW_FIXTURE": "3of5",
        ])
        defer { app.terminate() }
        openViewsPage(app)

        openNewView(app, identifier: "settings-views-new-search")
        let name = element(app, "settings-view-editor-name")
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The editor opens for a new view")
        name.click()
        name.typeText("Preview check")
        // The click has to reach the field: typing lands here, not in whatever else has focus.
        XCTAssertEqual(controlValue(name), "Preview check")
        let query = element(app, "settings-view-editor-query")
        query.click()
        query.typeText("is:pr is:open")

        element(app, "settings-view-editor-preview").click()

        let summary = element(app, "settings-view-preview-summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 5), "The preview states what it fetched")
        XCTAssertEqual(controlValue(summary), "3 of 5 fetched, 5 matches")
        XCTAssertTrue(app.staticTexts.matching(identifier: "settings-view-preview-row-2").firstMatch.exists,
            "The third shown row is there")
        XCTAssertFalse(app.staticTexts.matching(identifier: "settings-view-preview-row-3").firstMatch.exists,
            "A fourth row is not shown even though five were fetched")
        XCTAssertFalse(element(app, "settings-view-preview-incomplete").exists,
            "A complete answer must not warn that it may be incomplete")
        XCTAssertFalse(element(app, "settings-view-preview-note").exists,
            "and it needs no explanation line either")
    }

    /// An unknown membership reaches the screen as "unknown", never as a zero result.
    func testViewsEditorPreviewSaysUnknownInsteadOfZero() throws {
        let dir = try profilesDirectory("preview-unknown")
        defer { try? FileManager.default.removeItem(at: dir) }

        let app = launch(count: 3, environment: [
            "GHPR_PROFILES_DIR": dir.path,
            "GHPR_VIEWS_PREVIEW_FIXTURE": "membershipUnknown",
        ])
        defer { app.terminate() }
        openViewsPage(app)

        openNewView(app, identifier: "settings-views-new-search")
        let name = element(app, "settings-view-editor-name")
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Unknown check")
        // The click has to reach the field: typing lands here, not in whatever else has focus.
        XCTAssertEqual(controlValue(name), "Unknown check")
        let query = element(app, "settings-view-editor-query")
        query.click()
        query.typeText("is:pr")

        element(app, "settings-view-editor-preview").click()

        let summary = element(app, "settings-view-preview-summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(controlValue(summary), "0 of 0 fetched, total unknown",
            "An unknown total must not be shown as 0 matches")
        XCTAssertTrue(element(app, "settings-view-preview-incomplete").exists,
            "An incomplete answer has to say so")
    }

    /// The milestone editor is one field, because "which milestone" is one choice: a title is
    /// already the fact filtering compares, and a number only becomes one through a read. This
    /// drives it the way a person would and pins both answers: a bare number that nothing has
    /// resolved is refused beside the field, and the title saves as the binding's title.
    func testViewsMilestoneEditorTakesATitleAndRefusesAnUnresolvedNumber() throws {
        let dir = try profilesDirectory("milestone")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")

        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        openViewsPage(app)

        openNewView(app, identifier: "settings-views-new-milestone")
        let name = element(app, "settings-view-editor-name")
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The editor opens for a new milestone view")
        name.click()
        name.typeText("Release check")
        XCTAssertEqual(controlValue(name), "Release check", "The click has to reach the name field")

        let form = editorForm(app)
        // Two fields, one stored `owner/name`: the organization is answered first because the
        // repository field stays disabled until it is.
        let org = element(app, "settings-view-editor-milestone-org")
        XCTAssertTrue(scrollIntoView(org, in: form), "The organization field has to be reachable")
        org.click()
        org.typeText("SampleOrg")
        XCTAssertEqual(controlValue(org), "SampleOrg")

        let repo = element(app, "settings-view-editor-milestone-repo")
        repo.click()
        repo.typeText("sampleorg")
        XCTAssertEqual(controlValue(repo), "sampleorg",
                       "the repository field holds the name alone; the owner stays in the field above")

        let milestone = element(app, "settings-view-editor-milestone")
        XCTAssertTrue(milestone.exists, "The one milestone field is on the page")
        milestone.click()
        milestone.typeText("42")
        XCTAssertEqual(controlValue(milestone), "42", "The field takes a number as typed")

        let commit = element(app, "settings-view-editor-commit")
        XCTAssertTrue(scrollIntoView(commit, in: form), "Commit has to be reachable before clicking it")
        commit.click()

        let issue = element(app, "settings-view-editor-issue-milestone_number_unresolved")
        XCTAssertTrue(issue.waitForExistence(timeout: 5),
            "A number nobody resolved is refused beside the field instead of saved as a view that matches nothing")
        XCTAssertTrue(element(app, "settings-view-editor-name").exists,
            "A refused commit leaves the editor open on what the person typed")

        // The same field takes the title, which needs no lookup and is what filtering compares.
        milestone.click()
        milestone.typeKey("a", modifierFlags: .command)
        milestone.typeText("api-2.4.1")
        XCTAssertEqual(controlValue(milestone), "api-2.4.1")
        name.click()
        XCTAssertEqual(controlValue(milestone), "api-2.4.1",
            "Leaving the field keeps the typed title while its validation state settles")
        // The refusal added a line above the buttons, so the same click has to be brought back
        // into view instead of landing where Commit used to be.
        XCTAssertTrue(scrollIntoView(commit, in: form),
            "Commit has to be reachable again after the refusal grew the form")
        XCTAssertTrue(commit.isEnabled, "A valid title leaves Commit enabled")
        commit.click()
        let editor = element(app, "settings-view-editor-name")
        let editorRemainsOpen = editor.waitForExistence(timeout: 2)
        let remainingIssues = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings-view-editor-issue-"))
            .allElementsBoundByIndex.map(\.label)
        XCTAssertFalse(editorRemainsOpen,
            "A title is enough to commit, so the editor closes; remaining issues: \(remainingIssues)")
        XCTAssertTrue(element(app, "settings-view-row-release-check").waitForExistence(timeout: 2),
            "A valid title creates the view in the unsaved catalog")

        element(app, "settings-window-save").click()
        let document = try profileDocument(at: file)
        let profiles = try XCTUnwrap(document["profiles"] as? [[String: Any]])
        let profile = try XCTUnwrap(profiles.first { $0["id"] as? String == "personal-default" })
        let views = try XCTUnwrap(profile["views"] as? [[String: Any]])
        let saved = try XCTUnwrap(views.first { $0["name"] as? String == "Release check" })
        let source = saved["source"] as? [String: Any]
        let binding = source?["milestone"] as? [String: Any]
        XCTAssertEqual(binding?["repo"] as? String, "SampleOrg/sampleorg")
        XCTAssertEqual(binding?["title"] as? String, "api-2.4.1", "The title is what the view saves")
        XCTAssertNil(binding?["number"] as? Int, "A typed title names no GitHub number, and none is invented")
    }

    /// Asking for a preview is a read: it must not write the file, even with a draft that
    /// was never saved.
    func testViewsEditorPreviewLeavesTheFileAlone() throws {
        let dir = try profilesDirectory("preview-readonly")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")

        let app = launch(count: 3, environment: [
            "GHPR_PROFILES_DIR": dir.path,
            "GHPR_VIEWS_PREVIEW_FIXTURE": "3of5",
        ])
        defer { app.terminate() }
        openViewsPage(app)

        openNewView(app, identifier: "settings-views-new-search")
        let name = element(app, "settings-view-editor-name")
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Unsaved draft")
        // The click has to reach the field: typing lands here, not in whatever else has focus.
        XCTAssertEqual(controlValue(name), "Unsaved draft")
        let query = element(app, "settings-view-editor-query")
        query.click()
        query.typeText("is:pr")
        // The draft has to be valid before a preview can exist, so prove the text landed
        // instead of blaming the preview when the field never received it.
        XCTAssertEqual(controlValue(query), "is:pr", "The query field has to hold what was typed")

        // The button sits at the bottom of a scrolling form, so it has to be brought into
        // view before the click can land; clicking an off-screen point proves nothing.
        let preview = element(app, "settings-view-editor-preview")
        XCTAssertTrue(scrollIntoView(preview, in: editorForm(app)),
            "The Preview button has to be reachable before clicking it")
        preview.click()
        let summary = element(app, "settings-view-preview-summary")
        if !summary.waitForExistence(timeout: 5) {
            let labels = app.staticTexts.allElementsBoundByIndex.map { $0.label }
            XCTFail("The preview did not appear for a valid draft; labels: \(labels)")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
            "A preview must not create or write profiles.json")
    }

    /// The conditions and the raw query are two views of one string: editing either has to
    /// move the other, or the page would show one query and search for another.
    func testViewsEditorKeepsConditionsAndQueryInStep() throws {
        let dir = try profilesDirectory("conditions")
        defer { try? FileManager.default.removeItem(at: dir) }

        let app = launch(count: 3, environment: [
            "GHPR_PROFILES_DIR": dir.path,
            "GHPR_VIEWS_PREVIEW_FIXTURE": "3of5",
        ])
        defer { app.terminate() }
        openViewsPage(app)

        openNewView(app, identifier: "settings-views-new-search")
        let name = element(app, "settings-view-editor-name")
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Conditions check")
        // The click has to reach the field: typing lands here, not in whatever else has focus.
        XCTAssertEqual(controlValue(name), "Conditions check")
        let query = element(app, "settings-view-editor-query")
        query.click()
        query.typeText("is:pr is:open")
        XCTAssertEqual(controlValue(query), "is:pr is:open")

        // Control → text.
        let state = element(app, "settings-view-editor-state")
        state.radioButtons["Closed"].click()
        XCTAssertEqual(controlValue(query), "is:closed is:pr",
            "Choosing a state has to rewrite the query, keeping what the form does not model")
        element(app, "settings-view-editor-assignee").click()
        XCTAssertEqual(controlValue(query), "is:closed assignee:@me is:pr")

        // Text → control: the reverse direction is what a one-way sync would fail.
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText("is:open")
        XCTAssertEqual(controlValue(query), "is:open", "Select-all and retype has to replace the query")
        XCTAssertEqual(waitForSelectedSegment(of: state, toBe: "Open"), "Open",
            "Typing a state back into the query has to select it in the form")
    }

    func testNewProfileTemplateCreatesAndPersistsTheProfile() throws {
        let dir = try profilesDirectory("template-create")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")
        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }

        app.windows["UIUX Fixtures"].buttons["uiux-open-settings"].click()
        XCTAssertTrue(app.windows["Settings"].waitForExistence(timeout: 5))
        selectSettingsPage(app, rawValue: "profiles")
        element(app, "settings-profiles-new").click()
        XCTAssertTrue(element(app, "new-profile-template-sheet").waitForExistence(timeout: 5))
        let templateHero = element(app, "new-profile-agent-hero")
        XCTAssertTrue(templateHero.waitForExistence(timeout: 5),
            "The template sheet leads with the Coding Agent hero card")
        let templateCopy = element(app, "new-profile-copy-agent-prompt")
        XCTAssertTrue(templateCopy.exists,
            "The template sheet has the same Agent Prompt entry point")
        let templatePicker = element(app, "new-profile-template-picker")
        XCTAssertTrue(templatePicker.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(templateCopy.frame.minY, templateHero.frame.minY)
        XCTAssertLessThanOrEqual(templateCopy.frame.maxY, templateHero.frame.maxY)
        XCTAssertLessThanOrEqual(templateHero.frame.maxY, templatePicker.frame.minY + 1,
            "The hero card sits above the manual templates")

        element(app, "new-profile-template-focus_mode").click()
        let name = element(app, "new-profile-name")
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("UI Smoke Focus")
        let identifier = element(app, "new-profile-identifier")
        identifier.click()
        identifier.typeKey("a", modifierFlags: .command)
        identifier.typeText("ui-smoke-focus")
        element(app, "new-profile-create").click()

        let nameField = element(app, "settings-profile-name")
        XCTAssertTrue(nameField.waitForExistence(timeout: 8))
        XCTAssertEqual(waitForFieldValue(nameField, toBe: "UI Smoke Focus"), "UI Smoke Focus",
            "The context bar switches to the newly created profile")
        XCTAssertFalse(element(app, "new-profile-template-sheet").exists)
        let document = try profileDocument(at: file)
        XCTAssertEqual(document["schemaVersion"] as? Int, 2)
        let profiles = try XCTUnwrap(document["profiles"] as? [[String: Any]])
        let created = try XCTUnwrap(profiles.first { $0["id"] as? String == "ui-smoke-focus" })
        XCTAssertEqual(created["name"] as? String, "UI Smoke Focus")
        XCTAssertEqual(created["notificationMode"] as? String, "focus_mute")
        XCTAssertGreaterThan((created["views"] as? [[String: Any]] ?? []).count, 0)

        nameField.click()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeText("Edited Focus Draft")
        let switcher = element(app, "settings-profile-switcher")
        switcher.click()
        element(app, "settings-profile-switch-item-personal-default").click()
        XCTAssertTrue(element(app, "settings-profile-switch-cancel").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "settings-profile-switch-save").exists)
        XCTAssertTrue(element(app, "settings-profile-switch-discard").exists)
        element(app, "settings-profile-switch-cancel").click()
        XCTAssertEqual(controlValue(nameField), "Edited Focus Draft",
            "Cancel keeps the currently selected profile and its draft")

        switcher.click()
        element(app, "settings-profile-switch-item-personal-default").click()
        element(app, "settings-profile-switch-discard").click()
        XCTAssertNotEqual(waitForFieldValue(nameField, toDifferFrom: "Edited Focus Draft"), "Edited Focus Draft",
            "Discard switches to the other profile without saving the draft")

        nameField.click()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeText("Saved Personal Draft")
        switcher.click()
        element(app, "settings-profile-switch-item-ui-smoke-focus").click()
        element(app, "settings-profile-switch-save").click()
        XCTAssertEqual(waitForFieldValue(nameField, toBe: "UI Smoke Focus"), "UI Smoke Focus",
            "Save commits the current profile before switching")
        let savedDocument = try profileDocument(at: file)
        let savedPersonal = try XCTUnwrap(
            (savedDocument["profiles"] as? [[String: Any]])?.first { $0["id"] as? String == "personal-default" }
        )
        XCTAssertEqual(savedPersonal["name"] as? String, "Saved Personal Draft",
            "Save commits the current profile before switching")
    }

    func testProfilesTwoColumnLayoutFitsTheMinimumWindow() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-profiles-layout-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        app.windows["UIUX Fixtures"].buttons["uiux-open-settings"].click()
        let settings = app.windows["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        selectSettingsPage(app, rawValue: "profiles")

        XCTAssertEqual(settings.frame.width, 780, accuracy: 2,
            "Settings opens at its minimum width, where the layout has to fit")
        let windowFrame = settings.frame
        let allowed = windowFrame.insetBy(dx: -1, dy: -1)
        let sidebar = element(app, "settings-sidebar")
        XCTAssertEqual(sidebar.frame.width, 180, accuracy: 2,
            "The native sidebar keeps its fixed width")
        let profileWorkspace = element(app, "settings-profiles-workspace")
        XCTAssertTrue(profileWorkspace.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(profileWorkspace.frame.width, 600,
            "The profile editor receives the full right-hand column")
        let globalHeader = sidebar.staticTexts["Global"]
        XCTAssertTrue(globalHeader.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(globalHeader.frame.width, 30,
            "The native Global section heading is shown in full, not clipped to its last letters")
        XCTAssertGreaterThanOrEqual(globalHeader.frame.minX, sidebar.frame.minX + 4)
        XCTAssertLessThanOrEqual(globalHeader.frame.maxX, sidebar.frame.maxX - 4,
            "The Global section heading stays inside the sidebar's native insets")

        let context = element(app, "settings-profile-switcher")
        let sections = element(app, "settings-profile-sections")
        let agentHero = element(app, "settings-agent-hero")
        let agentBadges = element(app, "settings-agent-badges")
        let agentCopy = element(app, "settings-copy-agent-prompt")
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(sections.waitForExistence(timeout: 5))
        XCTAssertTrue(agentHero.waitForExistence(timeout: 5),
            "The Profiles pane shows the single-row Coding Agent hero bar")
        XCTAssertTrue(agentBadges.waitForExistence(timeout: 5))
        XCTAssertTrue(agentCopy.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("Personal"),
            "The closed profile switcher identifies the profile kind")
        XCTAssertTrue(context.label.contains("Active"),
            "The closed profile switcher identifies the active profile")
        XCTAssertGreaterThan(context.frame.width, 300,
            "The closed profile switcher exposes a full-row hit target, not just its title")
        XCTAssertGreaterThanOrEqual(context.frame.height, 24,
            "The closed profile switcher keeps a single-row height")
        XCTAssertLessThanOrEqual(context.frame.height, 40,
            "The closed profile switcher must not stretch the top bar vertically")
        let heroBand = sections.frame.minY - context.frame.maxY
        XCTAssertGreaterThanOrEqual(heroBand, 36,
            "A compact Coding Agent hero row occupies the space between the picker and the sections")
        XCTAssertLessThanOrEqual(heroBand, 80,
            "The Coding Agent hero row does not leave a blank band above the sections")
        XCTAssertLessThanOrEqual(agentHero.frame.height, 26,
            "The hero AX group's children stay on one row rather than stacking vertically")
        XCTAssertLessThanOrEqual(abs(agentBadges.frame.midY - agentCopy.frame.midY), 6,
            "The badges and copy button align on the same single hero row")
        XCTAssertGreaterThanOrEqual(agentHero.frame.width, profileWorkspace.frame.width - 32,
            "The Coding Agent hero bar spans the right pane")
        XCTAssertLessThanOrEqual(context.frame.maxY, agentHero.frame.minY + 2,
            "The Coding Agent hero bar sits below the profile picker")
        XCTAssertLessThanOrEqual(agentHero.frame.maxY, sections.frame.minY + 2,
            "The Coding Agent hero bar sits above the section picker")
        XCTAssertGreaterThanOrEqual(agentCopy.frame.minY, context.frame.maxY)
        XCTAssertLessThanOrEqual(agentCopy.frame.maxY, sections.frame.minY,
            "The copy button stays inside the hero band between picker and sections")
        let badgeSummary = agentBadges.label
        for name in ["Claude Code", "Codex", "VS Code", "OpenCode", "Pi", "OMP"] {
            XCTAssertTrue(badgeSummary.contains(name),
                "The badge group names \(name) for VoiceOver")
        }
        XCTAssertTrue(badgeSummary.contains("and more"),
            "The badge group says the six marks are examples, not the whole list")
        XCTAssertLessThanOrEqual(
            sections.frame.minY - profileWorkspace.frame.minY, 130,
            "The segmented picker stays pinned under the profile bar and one-row hero")
        XCTAssertGreaterThanOrEqual(
            sections.frame.width,
            profileWorkspace.frame.width - 48,
            "The segmented picker fills the right pane up to its horizontal insets"
        )
        let sectionSegments = ["Basic & Team", "Views & Menu Bar", "Advanced"].map { title in
            sections.radioButtons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        }
        let firstSegmentMinX = sectionSegments.map(\.frame.minX).min() ?? .greatestFiniteMagnitude
        let lastSegmentMaxX = sectionSegments.map(\.frame.maxX).max() ?? -.greatestFiniteMagnitude
        let firstSegmentMinY = sectionSegments.map(\.frame.minY).min() ?? .greatestFiniteMagnitude
        XCTAssertEqual(firstSegmentMinX, sections.frame.minX, accuracy: 8,
            "The first rendered segment starts at the picker’s left inset")
        XCTAssertEqual(lastSegmentMaxX, sections.frame.maxX, accuracy: 8,
            "The last rendered segment reaches the picker’s right inset")
        XCTAssertEqual(firstSegmentMinY, sections.frame.minY, accuracy: 8,
            "The rendered segments sit inside the picker’s top edge")
        XCTAssertLessThanOrEqual(
            firstSegmentMinY - profileWorkspace.frame.minY, 125,
            "The first segment stays near the top of the content pane")
        for id in [
            "settings-profile-switcher", "settings-profiles-new", "settings-profiles-actions",
            "settings-profile-sections", "settings-profile-name", "settings-profile-icon",
            "settings-profile-icon-preview", "settings-profile-accent",
            "settings-profile-accent-swatch-blue", "settings-window-cancel", "settings-window-save",
            "settings-copy-agent-prompt"
        ] {
            let control = element(app, id)
            XCTAssertTrue(control.waitForExistence(timeout: 5), "Missing Profiles control: \(id)")
            XCTAssertTrue(allowed.contains(control.frame),
                "\(id) is clipped by the minimum-width window: \(control.frame) vs \(windowFrame)")
        }
        let iconContainer = element(app, "settings-profile-icon-preview")
        XCTAssertTrue(iconContainer.waitForExistence(timeout: 3),
            "The 24pt icon preview container is exposed as an accessibility group")
        XCTAssertEqual(iconContainer.frame.width, 24, accuracy: 2)
        XCTAssertEqual(iconContainer.frame.height, 24, accuracy: 2)
        let iconSymbol = app.images.matching(identifier: "settings-profile-icon-preview-symbol").firstMatch
        XCTAssertTrue(iconSymbol.waitForExistence(timeout: 3),
            "The SF Symbol remains a separate image inside the 24pt preview container")
        XCTAssertGreaterThan(iconSymbol.frame.width, 0)
        XCTAssertGreaterThan(iconSymbol.frame.height, 0)
        XCTAssertTrue(iconContainer.frame.contains(iconSymbol.frame),
            "The symbol's accessibility bounds stay inside the actual preview container")
        for title in ["Name", "Icon", "Accent Color"] {
            let label = app.staticTexts[title].firstMatch
            XCTAssertTrue(label.waitForExistence(timeout: 3), "Missing visible field label: \(title)")
            XCTAssertTrue(allowed.contains(label.frame), "The \(title) field label is clipped")
        }
        XCTAssertEqual(element(app, "settings-profile-name").label, "Name")
        XCTAssertEqual(element(app, "settings-profile-icon").label, "SF Symbol")
        XCTAssertEqual(element(app, "settings-profile-accent").label, "Accent Color")
        for title in ["Basic & Team", "Views & Menu Bar", "Advanced"] {
            let segment = sections.radioButtons.matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(segment.waitForExistence(timeout: 3), "Missing section segment: \(title)")
            XCTAssertTrue(allowed.contains(segment.frame),
                "The \(title) segment is clipped: \(segment.frame) vs \(windowFrame)")
        }
        let name = element(app, "settings-profile-name")
        let save = element(app, "settings-window-save")
        let cancel = element(app, "settings-window-cancel")
        let longName = "A very long profile name that must leave room for New and the actions menu"
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText(longName)
        XCTAssertEqual(waitForFieldValue(name, toBe: longName), longName)
        XCTAssertTrue(element(app, "settings-window-unsaved").exists,
            "The fixed bottom bar marks the unsaved profile draft")
        XCTAssertTrue(context.label.contains(longName),
            "The context menu reflects the name being edited")
        XCTAssertLessThanOrEqual(context.frame.maxX, element(app, "settings-profiles-new").frame.minX)
        XCTAssertLessThanOrEqual(element(app, "settings-profiles-new").frame.maxX,
            element(app, "settings-profiles-actions").frame.minX)
        XCTAssertLessThan(context.frame.minY, sections.frame.minY,
            "The Profile context bar stays above the section picker")
        XCTAssertLessThan(sections.frame.minY, name.frame.minY,
            "The section picker stays above the form")
        let topGap = sections.frame.minY - windowFrame.minY
        XCTAssertGreaterThan(topGap, 0)
        XCTAssertLessThanOrEqual(topGap, 170,
            "The section picker must sit just under the context bar and hero, not float mid-window with a blank band above it")
        XCTAssertGreaterThan(cancel.frame.minY, name.frame.minY,
            "Cancel stays in the bottom bar")
        XCTAssertGreaterThan(save.frame.minY, name.frame.minY, "Cancel / Save stay in the bottom bar")
        XCTAssertLessThanOrEqual(cancel.frame.maxX, windowFrame.maxX - 8)
        XCTAssertLessThanOrEqual(save.frame.maxX, windowFrame.maxX - 8)
        sections.radioButtons["Advanced"].click()
        let preset = element(app, "settings-profile-blocker-preset")
        XCTAssertTrue(preset.waitForExistence(timeout: 5))
        XCTAssertTrue(allowed.contains(preset.frame))
        XCTAssertTrue(element(app, "settings-profile-custom-thresholds").exists)
        XCTAssertTrue(element(app, "settings-profile-badge-policy").exists)
        XCTAssertTrue(element(app, "settings-profile-inactive-behavior").exists)
    }

    func testProfileDuplicateAndActiveDeleteKeepTheStoreAndSelectionInSync() throws {
        let dir = try profilesDirectory("profile-duplicate-delete")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profiles.json")
        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": dir.path])
        defer { app.terminate() }
        app.windows["UIUX Fixtures"].buttons["uiux-open-settings"].click()
        XCTAssertTrue(app.windows["Settings"].waitForExistence(timeout: 5))
        selectSettingsPage(app, rawValue: "profiles")

        element(app, "settings-profiles-actions").click()
        menuItem(app, "settings-profiles-duplicate").click()
        let switcher = element(app, "settings-profile-switcher")
        let duplicateID = try XCTUnwrap(waitForFieldValue(switcher, toDifferFrom: "personal-default"))
        XCTAssertNotEqual(duplicateID, "personal-default")
        var document = try profileDocument(at: file)
        XCTAssertEqual(document["activeProfileID"] as? String, "personal-default")
        XCTAssertEqual((document["profiles"] as? [[String: Any]])?.count, 2)

        element(app, "settings-profiles-actions").click()
        menuItem(app, "settings-profiles-activate").click()
        document = try profileDocument(at: file)
        XCTAssertEqual(document["activeProfileID"] as? String, duplicateID)

        element(app, "settings-profile-sections").radioButtons["Advanced"].click()
        element(app, "settings-profile-delete").click()
        XCTAssertTrue(element(app, "settings-profile-delete-cancel").waitForExistence(timeout: 5))
        element(app, "settings-profile-delete-cancel").click()
        XCTAssertEqual(controlValue(switcher), duplicateID)
        XCTAssertEqual((try profileDocument(at: file)["profiles"] as? [[String: Any]])?.count, 2)

        element(app, "settings-profile-delete").click()
        element(app, "settings-profile-delete-confirm").click()
        XCTAssertEqual(waitForFieldValue(switcher, toBe: "personal-default"), "personal-default")
        document = try profileDocument(at: file)
        XCTAssertEqual(document["activeProfileID"] as? String, "personal-default")
        XCTAssertEqual((document["profiles"] as? [[String: Any]])?.count, 1)
        let defaultProfile = try XCTUnwrap(
            (document["profiles"] as? [[String: Any]])?.first { $0["id"] as? String == "personal-default" }
        )
        let persistedDefaultName = try XCTUnwrap(defaultProfile["name"] as? String)
        XCTAssertTrue(switcher.label.contains("Active"),
            "The closed Profile row visibly marks the repaired default as active")
        switcher.click()
        let activeItem = menuItem(app, "settings-profile-switch-item-personal-default")
        XCTAssertTrue(activeItem.waitForExistence(timeout: 5))
        let nativeAXTitle = activeItem.title
        let menuItemDiagnostics = "identifier '\(activeItem.identifier)', label '\(activeItem.label)', title '\(nativeAXTitle)', value '\(String(describing: activeItem.value))'"
        XCTAssertTrue(nativeAXTitle.contains(persistedDefaultName),
            "Native menu AX item \(menuItemDiagnostics) must expose persisted Profile name '\(persistedDefaultName)'")
        XCTAssertTrue(nativeAXTitle.contains("Active"),
            "Native menu AX item \(menuItemDiagnostics) exposes the active Profile")
    }

    private func waitForFieldValue(_ field: XCUIElement, toBe expected: String) -> String? {
        let deadline = Date().addingTimeInterval(5)
        var value = controlValue(field)
        while value != expected, Date() < deadline {
            usleep(100_000)
            value = controlValue(field)
        }
        return value
    }

    private func waitForFieldValue(_ field: XCUIElement, toDifferFrom previous: String) -> String? {
        let deadline = Date().addingTimeInterval(5)
        var value = controlValue(field)
        while value == previous, Date() < deadline {
            usleep(100_000)
            value = controlValue(field)
        }
        return value
    }

    func testSettingsSixPagesAndWindowReuseResetNavigation() {
        // Point the Profiles page at an empty directory: with no `profiles.json` the
        // store derives the built-in personal profile, so the page's landmark is the same on
        // any machine (CI included) instead of following a human's real profiles.
        let profilesDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-profiles-settingsnav-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profilesDir) }
        let app = launch(count: 3, environment: ["GHPR_PROFILES_DIR": profilesDir.path])
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        controls.buttons["uiux-open-settings"].click()
        XCTAssertTrue(app.windows["Settings"].waitForExistence(timeout: 5))
        // Content size is asserted by the fixture's AppKit smoke capture. An
        // accessibility element covering the root reads 12pt short on macOS 26 and
        // intercepts hit testing, so it cannot serve as the measurement here.
        let pages: [(String, String)] = [
            ("profiles", "settings-profiles-new"),
            ("general", "settings-launch-at-login"),
            ("pullRequests", "settings-show-drafts"),
            ("alerts", "settings-enable-notifications"), ("integrations", "settings-jira"),
            ("advanced", "settings-show-onboarding-again")
        ]
        // Move off the page Settings opens on, so the first absence check below is real.
        selectSettingsPage(app, rawValue: "advanced")
        for (page, landmark) in pages {
            // A landmark that is already there before the switch proves nothing: the
            // assertion would pass on every page and the walk could break silently.
            XCTAssertFalse(element(app, landmark).exists,
                "Settings landmark \(landmark) was already present before selecting \(page)")
            selectSettingsPage(app, rawValue: page)
            XCTAssertTrue(element(app, landmark).waitForExistence(timeout: 5), "Missing settings landmark \(landmark)")
        }
        // The arrow walk below is only load-bearing because the loop above proved each
        // landmark belongs to one page. Delete that guard and these statements fall back
        // to always-true, since any page could satisfy the next landmark.
        selectSettingsPage(app, rawValue: "profiles")
        for (_, landmark) in pages.dropFirst() {
            app.typeKey(.downArrow, modifierFlags: [])
            XCTAssertTrue(element(app, landmark).waitForExistence(timeout: 5),
                "Native sidebar arrow navigation must select \(landmark)")
            XCTAssertTrue(element(app, "settings-sidebar").exists)
        }
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(element(app, "settings-jira").waitForExistence(timeout: 5))
        selectWindow(app, named: "UIUX Fixtures")
        controls.buttons["uiux-open-settings"].click()
        XCTAssertEqual(app.windows.matching(identifier: "Settings").count, 1)
        XCTAssertTrue(element(app, "settings-launch-at-login").waitForExistence(timeout: 5))
        expectLog(app, "Settings window reused; page reset to general")
        app.windows["Settings"].buttons["Cancel"].click()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.windows["Settings"])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
    }

    func testSettingsDraftSurvivesNavigationAndHonorsCancelSave() {
        let app = launch(count: 3)
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        let settings = app.windows["Settings"]
        controls.buttons["uiux-open-settings"].click()
        selectSettingsPage(app, rawValue: "pullRequests")
        let showDrafts = element(app, "settings-show-drafts")
        XCTAssertTrue(showDrafts.waitForExistence(timeout: 5))
        let savedValue = controlValue(showDrafts)
        XCTAssertNotNil(savedValue, "The checkbox must expose its saved value")
        showDrafts.click()
        let editedValue = controlValue(showDrafts)
        XCTAssertNotEqual(editedValue, savedValue, "Editing must change the draft")
        selectSettingsPage(app, rawValue: "general")
        selectSettingsPage(app, rawValue: "pullRequests")
        XCTAssertEqual(controlValue(showDrafts), editedValue, "Page switches must preserve the same draft")
        settings.buttons["Cancel"].click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        controls.buttons["uiux-open-settings"].click()
        selectSettingsPage(app, rawValue: "pullRequests")
        XCTAssertEqual(controlValue(showDrafts), savedValue, "Cancel must discard the draft")
        showDrafts.click()
        settings.buttons["Save"].click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        controls.buttons["uiux-open-settings"].click()
        selectSettingsPage(app, rawValue: "pullRequests")
        XCTAssertEqual(controlValue(showDrafts), editedValue, "Save must retain the edited value after reopening")
    }

    func testCustomHoverTooltipsPreserveRowAndChildActions() {
        let app = launch(count: 3)
        defer { app.terminate() }
        open(app)
        let panel = element(app, "uiux-panel")
        let jira = element(app, "pr-jira-1001")
        let jiraExplanation = "This is the Jira ticket linked to this PR."
        let jiraTip = panel.staticTexts[jiraExplanation]
        jira.hover()
        XCTAssertTrue(jiraTip.waitForExistence(timeout: 3), "The custom overlay must appear inside the panel")
        let attachment = XCTAttachment(screenshot: panel.screenshot())
        attachment.name = "Jira custom tooltip in native popover"
        attachment.lifetime = .keepAlways
        add(attachment)
        element(app, "panel-search").hover()
        XCTAssertTrue(jiraTip.waitForNonExistence(timeout: 3), "Leaving Jira must hide its tooltip")
        panel.staticTexts["Draft"].hover()
        let draftTip = panel.staticTexts["This PR is a draft and not ready for review."]
        XCTAssertTrue(draftTip.waitForExistence(timeout: 3), "Passive badges must retain custom tooltips")
        jira.click()
        expectLog(app, "openJira(1001)")
        let log = element(app, "uiux-action-log")
        let logText = (log.value as? String) ?? log.label
        XCTAssertEqual(logText.components(separatedBy: "openJira(1001)").count - 1, 1, "The child action must run exactly once")
        XCTAssertFalse(logText.contains("openPR("), "Jira must not activate the row")
        element(app, "pr-row-1001").coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.1)).click()
        expectLog(app, "openPR(1001)")
        element(app, "panel-search").hover()
        XCTAssertTrue(draftTip.waitForNonExistence(timeout: 3))

        // Enter through the padding, where compact glyph-sized trackers used to miss.
        for (id, explanation) in [
            ("pr-cmux-1001", "This PR is currently open as a tab in cmux."),
            ("pr-ci-1001", "1 workflows passed"),
            ("pr-jira-1001", jiraExplanation)
        ] {
            let target = element(app, id)
            XCTAssertTrue(target.exists)
            let edgeOffset: CGFloat = id == "pr-cmux-1001" ? -3 : 2
            target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                .withOffset(CGVector(dx: 0, dy: edgeOffset)).hover()
            XCTAssertTrue(panel.staticTexts[explanation].waitForExistence(timeout: 2), "Hover near the upper edge of \(id)")
            let image = XCTAttachment(screenshot: panel.screenshot())
            image.name = "Hover target \(id)"
            image.lifetime = .keepAlways
            add(image)
        }

        element(app, "panel-category-mentions").click()
        let conflict = element(app, "pr-conflict-1003")
        XCTAssertTrue(conflict.waitForExistence(timeout: 3))
        conflict.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -3)).hover()
        XCTAssertTrue(panel.staticTexts["This PR has conflicts with the base branch."].waitForExistence(timeout: 2))
        let conflictImage = XCTAttachment(screenshot: panel.screenshot())
        conflictImage.name = "Conflict tooltip in native popover"
        conflictImage.lifetime = .keepAlways
        add(conflictImage)
        element(app, "pr-jira-1003").hover()
        XCTAssertTrue(panel.staticTexts[jiraExplanation].waitForExistence(timeout: 2))
        element(app, "panel-category-all").click()
        element(app, "panel-search").hover()
        XCTAssertTrue(panel.staticTexts[jiraExplanation].waitForNonExistence(timeout: 2))

        // Native UI closure covers a visible tooltip; pending cancellation is also
        // exercised without XCTest's per-action idle wait by HoverTooltipLifecycleTests.
        jira.hover()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonExistence(timeout: 3), "Escape must close the panel while hovering")
        let lateTip = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: app.staticTexts[jiraExplanation])
        lateTip.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [lateTip], timeout: 0.8), .completed, "No tooltip may arrive after closure")
        open(app)
        XCTAssertFalse(panel.staticTexts[jiraExplanation].exists, "Reopening must not revive a stale tooltip")
        XCTAssertFalse(panel.staticTexts["This PR is a draft and not ready for review."].exists)
    }

    func testActivityDigestOlderThanFiveExpiredAndOrdinaryWindowReuse() {
        let app = launch(count: 3)
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        controls.buttons["uiux-open-activity"].click()
        XCTAssertTrue(app.windows["Activity"].waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, "activity-digest-context").exists)
        let selection = element(app, "uiux-digest-selection")
        selectWindow(app, named: "UIUX Fixtures")
        selection.click()
        app.menuItems["Older than five batches"].click()
        controls.buttons["uiux-open-digest"].click()
        XCTAssertTrue(element(app, "activity-digest-context").waitForExistence(timeout: 5))
        expectLog(app, "digest=fixture-digest-6")
        selectWindow(app, named: "UIUX Fixtures")
        selection.click()
        app.menuItems["Expired / missing"].click()
        controls.buttons["uiux-open-digest"].click()
        XCTAssertTrue(app.staticTexts["This notification is no longer available in local history"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.matching(identifier: "Activity").count, 1)
        XCTAssertTrue(app.windows["Activity"].buttons["Observe now"].exists)
        selectWindow(app, named: "UIUX Fixtures")
        controls.buttons["uiux-open-activity"].click()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element(app, "activity-digest-context"))
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
        XCTAssertEqual(app.windows.matching(identifier: "Activity").count, 1)
        expectLog(app, "digest=none")
    }

    /// Reading a card is not dismissing it. The card stays — it is the recorded notification, not a
    /// queue entry — the unread dot goes away and the action disables itself. A new event on the same
    /// pull request and reason then reopens that same card as unread with both events under it, which
    /// is the fixture's grouping rule: one card per pull request and reason, fifteen minutes wide.
    func testActivityCardMarkReadKeepsTheCardAndANewEventReopensIt() {
        let app = launch(count: 3)
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        controls.buttons["uiux-open-activity"].click()
        let card = element(app, "activity-card-ledger-fixture-event-0")
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        // The card's action is "Mark as read"; the id keeps the test about the behaviour rather than
        // about the wording.
        let markRead = card.buttons["activity-card-mark-read"]
        XCTAssertTrue(markRead.waitForExistence(timeout: 5))
        XCTAssertTrue(markRead.isEnabled, "the first card is unread")

        markRead.click()
        // One event behind this card, and the fixture reports the ledger key count, not the card count.
        expectLog(app, "mark 1 event(s) read in memory")
        XCTAssertTrue(card.exists, "marking a card read does not remove the record of it")
        let disabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == false"),
                                                object: markRead)
        XCTAssertEqual(XCTWaiter.wait(for: [disabled], timeout: 5), .completed,
                       "a read card has nothing left to mark")

        selectWindow(app, named: "UIUX Fixtures")
        controls.buttons["uiux-new-activity-event"].click()
        selectWindow(app, named: "Activity")
        expectLog(app, "new activity event fixture-followup-1 in memory")
        // Same pull request, same reason, inside the fifteen minute window: the same card, now two
        // events and unread again. Its anchor does not move, which is what keeps a click on it stable.
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(app.windows["Activity"].staticTexts["2 events"].waitForExistence(timeout: 5),
                      "the new event joins the card it belongs to instead of drawing a second one")
        let reenabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"),
                                                 object: markRead)
        XCTAssertEqual(XCTWaiter.wait(for: [reenabled], timeout: 5), .completed,
                       "the added event arrives unread, so there is something to read again")
    }

    /// One reminder that collected two events twenty minutes apart draws two cards, and the oldest
    /// digest covered only the older one. The click has to land on the card it delivered — not on
    /// the newer card, which shares the same reminder and sits at the top where the list already
    /// was.
    func testDigestClickLandsOnTheCardItCoveredNotOnTheSharedReminder() {
        let app = launch(count: 3, extraArguments: ["--uiux-two-window-digest"])
        defer { app.terminate() }
        let controls = app.windows["UIUX Fixtures"]
        controls.buttons["uiux-open-activity"].click()
        let activity = app.windows["Activity"]
        XCTAssertTrue(activity.waitForExistence(timeout: 5))
        let scroll = activity.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        let newer = element(app, "activity-card-ledger-fixture-event-0")
        let older = element(app, "activity-card-ledger-fixture-event-0-earlier")
        XCTAssertTrue(newer.waitForExistence(timeout: 5))
        let top = newer.frame.minY
        let olderIsVisible = NSPredicate { _, _ in
            guard older.exists else { return false }
            let frame = older.frame
            return !frame.isEmpty && scroll.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        XCTAssertFalse(olderIsVisible.evaluate(with: older), "The older card starts below the fold")

        selectWindow(app, named: "UIUX Fixtures")
        controls.buttons["uiux-open-digest"].click()
        expectLog(app, "digest=fixture-digest-0")
        // A successful jump scrolls past the digest summary at the top of the lazy stack.
        let landed = XCTNSPredicateExpectation(predicate: olderIsVisible, object: older)
        XCTAssertEqual(XCTWaiter.wait(for: [landed], timeout: 5), .completed,
                       "The digest must scroll its covered card into the visible list")
        XCTAssertEqual(app.windows.matching(identifier: "Activity").count, 1)
        let movedUp = !newer.exists || newer.frame.minY < top - 20
        XCTAssertTrue(movedUp, "the list must scroll to the covered card instead of staying at the top")
    }

    func testFocusedDetailsEscapeRestoresOriginForKeyboardReturn() {
        let app = launch(count: 3)
        defer { app.terminate() }
        open(app)
        element(app, "pr-row-1001").coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.1)).rightClick()
        XCTAssertTrue(app.menuItems["Details…"].waitForExistence(timeout: 3))
        app.menuItems["Details…"].click()
        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element(app, "pr-row-1001").exists)
        app.typeKey(.return, modifierFlags: [])
        expectLog(app, "openPR(1001)")
    }
}
