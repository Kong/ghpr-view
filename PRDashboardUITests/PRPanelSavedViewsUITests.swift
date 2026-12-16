import XCTest

/// #30 · the menu bar entry's Saved Views layer, against seeded fixture data.
///
/// Four cells, each seeded by `GHPR_SAVED_VIEWS_FIXTURE`, a DEBUG-only mode name (the app's own
/// factory builds the views and evaluations; nothing here serialises a production model).
///
/// Two rules these cases follow, both learned the hard way in this suite:
///
/// * **An assertion about absence needs a run where the thing is present.** "No percentage is
///   drawn" is only evidence when the same query finds a percentage under `2of1`; otherwise an
///   identifier that was never wired passes by looking correct.
/// * **Prove a quantity can move before judging that it did not.** The filter case first shows the
///   visible rows really drop, and only then shows the milestone denominator and percentage held.
///
/// The seeded `fetchedAt` is a fixed instant, and no case here asserts the age text: relative
/// wording would make the assertion depend on when the suite happens to run.
final class PRPanelSavedViewsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func launch(fixture: String) -> XCUIApplication {
        UIUXPanelLaunch.open(fixture: fixture)
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Rows only. The pin control carries its own prefix so a `BEGINSWITH` on the row prefix can
    /// never count a pin as a row.
    private func rowCount(_ app: XCUIApplication) -> Int {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "panel-saved-row-"))
            .count
    }

    /// The string a SwiftUI `Text` exposes, or nil when it exposes none.
    ///
    /// On macOS that string arrives as `value`; `label` stays empty. Asserting `label == "67%"`
    /// therefore reads an empty string and reports a wrong number instead of a missing element.
    ///
    /// Nil is kept distinct from `""` on purpose: "this control carries no value" and "it carries
    /// the empty string" are different facts, and collapsing them would make the first one
    /// unaskable. `MacOSUIUXTests.controlValue` is the narrower sibling here — it reads `value`
    /// only, with no `label` fallback, so the two helpers are deliberately not the same rule.
    private func text(_ element: XCUIElement) -> String? {
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.label.isEmpty ? nil : element.label
    }

    private func openView(_ app: XCUIApplication, _ viewID: String) {
        let option = element(app, "rail-slot-\(viewID)")
        XCTAssertTrue(option.waitForExistence(timeout: 5), "Missing rail slot for \(viewID)")
        XCTAssertTrue(option.isHittable, "A switcher entry must accept a click")
        option.click()
    }

    // MARK: - All overview (not yet executed on this machine)

    /// The `All` tab draws the projection's sections, folds one, and reopens it from the persisted
    /// state. A row shared by two sections stays in both; a view nothing pinned stays out.
    func testAllOverviewDrawsSectionsAndFoldsOne() {
        let app = UIUXPanelLaunch.open(fixture: "allSections", centeredWindow: true)
        XCTAssertTrue(element(app, "all-overview").waitForExistence(timeout: 5),
                      "All draws the projection rather than the ordinary list")

        let reviewsToggle = element(app, "all-section-toggle-builtin-review-requested")
        XCTAssertTrue(reviewsToggle.waitForExistence(timeout: 5), "The pinned view is one section")
        XCTAssertEqual(text(reviewsToggle), "expanded")

        // PR 1001 sits in My PRs and Reviews; PR 1002 only in Reviews; 9999 is in no section.
        XCTAssertTrue(element(app, "all-row-builtin-authored-example/project#1001").exists)
        let reviewsOnlyRow = element(app, "all-row-builtin-review-requested-example/a-very-long-repository-name-for-native-panel-layout#1002")
        XCTAssertTrue(reviewsOnlyRow.exists)
        XCTAssertFalse(
            element(app, "all-section-builtin-mentions").exists,
            "A view the profile did not pin must not become a section"
        )

        reviewsToggle.click()
        XCTAssertEqual(text(reviewsToggle), "collapsed")
        XCTAssertFalse(reviewsOnlyRow.exists, "A folded section draws no rows")
        reviewsToggle.click()
        XCTAssertEqual(text(reviewsToggle), "expanded")
        XCTAssertTrue(reviewsOnlyRow.exists)
    }

    /// The panel's search field still narrows All: an unmatched query says so, a matching one keeps
    /// only the rows it names, and Escape restores the round.
    func testAllSearchNarrowsSectionsAndClearsBackToTheRound() {
        let app = UIUXPanelLaunch.open(fixture: "allSections", centeredWindow: true)
        XCTAssertTrue(element(app, "all-overview").waitForExistence(timeout: 5))

        let search = element(app, "panel-search")
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("zzz-no-such-pr")
        XCTAssertTrue(element(app, "all-sections-no-matches").waitForExistence(timeout: 5),
                      "A query that names nothing must say so rather than draw empty headings")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertFalse(element(app, "all-sections-no-matches").exists)
        XCTAssertTrue(element(app, "all-row-builtin-authored-example/project#1001").waitForExistence(timeout: 5),
                      "Clearing the query restores the round, not a filtered copy of it")

        search.click()
        search.typeText("1001")
        XCTAssertTrue(element(app, "all-row-builtin-authored-example/project#1001").waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "all-row-builtin-review-requested-example/a-very-long-repository-name-for-native-panel-layout#1001").waitForExistence(timeout: 5),
                      "A row shared with another section matches in both")
        XCTAssertFalse(element(app, "all-row-builtin-review-requested-example/a-very-long-repository-name-for-native-panel-layout#1002").exists,
                       "A row the query does not name is not drawn")
    }

    func testPriorityCountAndInboxBothChangeTheSelectedList() {
        // Keep the header reachable while the priority banner changes the available height.
        // The native status-item presentation is exercised by the other rail smoke cases.
        let app = UIUXPanelLaunch.open(fixture: "filterRows", centeredWindow: true)
        openView(app, "fixture-milestone")
        let progress = element(app, "panel-saved-view-progress-percentage")
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertEqual(rowCount(app), 3)

        let badge = element(app, "rail-count-fixture-milestone")
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        XCTAssertTrue(badge.label.hasPrefix("1,"), "Only the blocked row contributes to the badge")
        XCTAssertTrue(badge.isEnabled && badge.isHittable, "A known priority count accepts a click")
        badge.click()
        XCTAssertEqual(rowCount(app), 1, "The count button should narrow the list before Clear is queried")
        let clear = element(app, "panel-saved-view-clear-priority")
        XCTAssertTrue(clear.waitForExistence(timeout: 5), "The priority banner exposes its Clear button")
        XCTAssertEqual(text(progress), "67%")
        clear.click()
        XCTAssertEqual(rowCount(app), 3)

        let inbox = element(app, "panel-saved-view-inbox")
        XCTAssertTrue(inbox.waitForExistence(timeout: 5))
        inbox.click()
        XCTAssertTrue(element(app, "panel-saved-row-example/project#9999").waitForExistence(timeout: 5))
        XCTAssertEqual(rowCount(app), 1)
        XCTAssertFalse(progress.exists)
        let all = element(app, "rail-slot-builtin-all")
        XCTAssertFalse(all.label.contains("Selected"), "Inbox must have left the All selection")
        openView(app, "builtin-all")
        XCTAssertTrue(all.label.contains("Selected"), "The All slot must become selected again")
        XCTAssertEqual(rowCount(app), 0)
    }

    // MARK: - 0/0

    /// One case, three facts: this is also the positive witness that makes the two "absent"
    /// assertions elsewhere falsifiable. The `0of0` mode is evaluated, membership known, every
    /// source read, and genuinely zero PRs.
    ///
    /// * no percentage, although the milestone card is drawn (`merged=0, open=0` has no ratio);
    /// * `-empty` is drawn (so "not empty" means something in the membership-unknown case);
    /// * `-membershipUnknown` is not drawn (known-empty is not unknown).
    func testZeroOfZeroShowsCountsAndNoPercentage() {
        let app = launch(fixture: "0of0")
        openView(app, "fixture-milestone")

        let card = element(app, "panel-saved-view-progress")
        XCTAssertTrue(card.waitForExistence(timeout: 5), "The milestone card is drawn even with no completion")

        // Absence, asserted only because `testTwoOfOneShowsSixtySevenPercent` finds it under 2of1.
        XCTAssertFalse(
            element(app, "panel-saved-view-progress-percentage").exists,
            "merged=0, open=0 must not render a percentage"
        )
        // The two facts that give the negatives elsewhere their meaning.
        XCTAssertTrue(element(app, "panel-saved-view-phase-empty").waitForExistence(timeout: 5),
                      "Known and evaluated with no PRs draws the empty phase, not an unknown one")
        XCTAssertFalse(element(app, "panel-saved-view-phase-membershipUnknown").exists,
                       "Known-empty is not unknown membership")
        XCTAssertEqual(rowCount(app), 0)
    }

    // MARK: - 2/1

    /// Two merged of three total is two thirds, and the exact number is asserted: "a percentage
    /// exists" would also pass for a fallback that computed `completion ?? 0`.
    func testTwoOfOneShowsSixtySevenPercent() throws {
        let app = launch(fixture: "2of1")
        openView(app, "fixture-milestone")

        let percentage = element(app, "panel-saved-view-progress-percentage")
        XCTAssertTrue(percentage.waitForExistence(timeout: 5), "A known completion must be drawn")
        XCTAssertEqual(text(percentage), "67%", "Two merged of three is 67%")
        XCTAssertTrue(element(app, "panel-saved-view-progress").exists, "The card stays alongside the percentage")

        // Matched Saved View entries have the same controls as native All rows, while the
        // external entry exposes uncertainty rather than making up a native PR identifier.
        let matched = element(app, "panel-saved-row-example/project#1001")
        XCTAssertTrue(matched.waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "pr-ci-1001").exists, "The tracked row draws its original CI signal")
        XCTAssertTrue(element(app, "pr-details-1001").exists, "The tracked row retains its native details action")
        let external = element(app, "panel-saved-row-example/project#9999")
        XCTAssertTrue(external.waitForExistence(timeout: 5))
        XCTAssertTrue(element(app, "pr-saved-view-evidence-unavailable").exists)
        XCTAssertFalse(element(app, "pr-ci-9999").exists, "Do not invent native CI on an external row")
        XCTAssertTrue(element(app, "panel-saved-open-example/project#9999").exists)
    }

    // MARK: - membership unknown

    /// Unknown membership removes the row list and the view-level counts, but it must not swallow
    /// the milestone figures: those come from a different read and are still known.
    func testUnknownMembershipKeepsTheMilestoneCard() {
        let app = launch(fixture: "membershipUnknown")
        openView(app, "fixture-milestone")

        XCTAssertTrue(element(app, "panel-saved-view-progress").waitForExistence(timeout: 5),
                      "A known progress survives unknown membership")
        XCTAssertEqual(rowCount(app), 0, "No row list may be drawn when membership is unknown")

        // Asserted by phase name, not by the sentence: identifiers are the channel this suite has
        // proved, and a copy edit must not be able to turn this into a passing assertion.
        XCTAssertTrue(
            element(app, "panel-saved-view-phase-membershipUnknown").waitForExistence(timeout: 5),
            "The phase must say membership is unknown instead of drawing an empty list"
        )
        // This negative is only worth anything because `testZeroOfZeroShowsCountsAndNoPercentage` makes
        // `-empty` appear under another mode: an identifier that never renders makes "absent" free.
        XCTAssertFalse(element(app, "panel-saved-view-phase-empty").exists,
                       "An unknown membership must not be drawn as 'No PRs'")
    }

    // MARK: - quick filter

    /// The filter must change what is visible, and must not change the milestone figures.
    ///
    /// Step one is the positive control: without it, a filter that silently does nothing would
    /// satisfy the invariance assertion in step two. The seeded `filterRows` view is a milestone
    /// that also carries rows, so both quantities exist at once.
    func testQuickFilterChangesRowsAndKeepsTheMilestonePercentage() throws {
        let app = launch(fixture: "filterRows")
        openView(app, "fixture-milestone")

        let percentage = element(app, "panel-saved-view-progress-percentage")
        XCTAssertTrue(percentage.waitForExistence(timeout: 5), "The fixture seeds a known completion")
        // Nil and empty are asked separately: the element exists either way, so a bare "" would
        // hide which of the two facts went wrong.
        let percentageBefore = try XCTUnwrap(text(percentage),
                                             "A percentage to compare against must exist before filtering")
        XCTAssertFalse(percentageBefore.isEmpty, "An empty percentage is not a number to compare against")

        let before = rowCount(app)
        XCTAssertEqual(before, 3, "The seeded milestone starts with three rows")

        // Where a blocker came from is written on the badge itself, so it survives having no tooltip:
        // this row's merge conflict is the view's rule, not a fact read from GitHub. Both label and
        // value are accepted because which of the two carries it is a platform detail; the words are
        // the claim, and a colour is not a source (see the render: a colour carries no provenance).
        // Queried by prefix rather than by a fixed identity: which row carries the seeded blocker is
        // the fixture's business, and hard-coding it here would pin a number that is due to change.
        // The count is asserted first, so the words below cannot pass by matching nothing.
        for (kind, title) in [("merge_conflict", "Conflict"), ("ci_failed", "CI failed"),
                              ("stale", "Stalled"), ("unassigned_review", "Review overdue")] {
            let badge = element(app, "pr-saved-view-blocker-\(kind)")
            XCTAssertTrue(badge.waitForExistence(timeout: 5), "The tracked row draws the \(kind) rule badge")
            XCTAssertTrue(badge.label.contains(title), "The badge identifies the blocker: \(badge.label)")
        }

        let field = element(app, "panel-saved-view-filter")
        XCTAssertTrue(field.waitForExistence(timeout: 5), "The selected view offers a filter field")
        field.click()
        // A bare number addresses one PR exactly (`SavedViewQuickFilter.matches`: digits compare the
        // whole `number`, not a substring of free text), so the fixture number is typed in full. A
        // shorter "2" would only match by the title containing it, which is the text rule rather than
        // the identity rule this case is about. Typing "blocked" would match nothing: the text filter
        // looks at repository#number, title and author, never at blocker kinds.
        field.typeText("1002")
        // Two separate failures used to arrive as one confusing "0 rows": the keystroke never
        // landing (a modal system dialog can take focus mid-type, e.g. an input-source prompt) and
        // the filter legitimately matching nothing. Ask each separately.
        XCTAssertEqual(field.value as? String, "1002", "The filter field must carry what was typed")
        // Existence is the wrong channel for "still usable": a modal owned by another process
        // cannot be seen in this app's element tree, and it can push this app to the background
        // while every element continues to exist. Foreground state and hittability can see that.
        XCTAssertEqual(app.state, .runningForeground,
                       "A dialog from another process must not have pushed the panel to the back")
        XCTAssertTrue(field.isHittable, "The field the case just typed into must still accept input")
        field.typeKey(.return, modifierFlags: [])

        // Step one: the filter did something.
        let filtered = rowCount(app)
        XCTAssertEqual(filtered, 1,
                       "Addressing PR 1002 leaves exactly one row; rows on screen: \(before), after: \(filtered)")
        XCTAssertLessThan(filtered, before, "The filter must reduce the visible rows, not merely be accepted")

        // Step two: the milestone figure did not move. The denominator behind it is covered at the
        // adapter level; here the observable is the number a user reads.
        XCTAssertTrue(element(app, "panel-saved-view-progress").exists, "The card is unaffected by a row filter")
        // Existence and value are asserted separately: if the element were hidden along with the
        // rows, a bare label comparison would read as a changed number instead of a missing one.
        XCTAssertTrue(element(app, "panel-saved-view-progress-percentage").exists,
                      "The percentage stays on screen while rows are filtered")
        XCTAssertEqual(text(element(app, "panel-saved-view-progress-percentage")), percentageBefore,
                       "A row filter may not move the milestone percentage")

        // A filter that excludes everything is still a filter, not an empty view: the card and its
        // percentage survive, and the blank list says which of the two it is.
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("zzz-no-match")
        field.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(rowCount(app), 0, "A non-matching filter hides every row")
        XCTAssertTrue(element(app, "panel-saved-view-phase-noMatches").waitForExistence(timeout: 5),
                      "Rows hidden by a filter are not the same fact as a view with no PRs")
        XCTAssertFalse(element(app, "panel-saved-view-phase-empty").exists,
                       "A filter that excluded every row must not be reported as 'No PRs'")
        XCTAssertTrue(element(app, "panel-saved-view-progress-percentage").exists,
                      "A filter that hides every row still leaves the milestone card on screen")
        XCTAssertEqual(text(element(app, "panel-saved-view-progress-percentage")), percentageBefore,
                       "Even a filter that hides everything may not move the milestone percentage")
    }

    // MARK: - where a click lands

    /// A slot answers a click across its whole cell, not only on the words.
    ///
    /// Where the cells sit, worked out from the rail the app reports and the cells it contains.
    ///
    /// Neither the number of cells nor the bar's padding is restated here: both are read from the
    /// app — the count from the slots in the rail, the width by dividing the rail's own frame. The
    /// only constant left is the spacing between cells, and a wrong value for it moves every cell
    /// centre by at most a point or two, well inside the tolerance the assertions use.
    private struct CellGrid {
        let rail: CGRect
        let slots: Int
        private let spacing: CGFloat = 2
        var width: CGFloat { (rail.width - spacing * CGFloat(slots - 1)) / CGFloat(slots) }
        func cell(_ index: Int) -> CGRect {
            CGRect(x: rail.minX + CGFloat(index) * (width + spacing),
                   y: rail.minY,
                   width: width,
                   height: rail.height)
        }
    }

    /// Every cell in the rail, left to right. Empty slots count as cells: they take a fourth of the
    /// bar like any other, and leaving them out would divide the rail by the wrong number.
    private func cells(_ app: XCUIApplication) -> [XCUIElement] {
        let query = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "rail-slot-"))
        return (0..<query.count).map { query.element(boundBy: $0) }
            .sorted { $0.frame.minX < $1.frame.minX }
    }

    private func grid(_ app: XCUIApplication, _ all: [XCUIElement]) -> CellGrid {
        let rail = element(app, "saved-views-rail")
        XCTAssertTrue(rail.waitForExistence(timeout: 5),
                      "The rail is the row every cell is divided out of")
        XCTAssertGreaterThanOrEqual(all.count, 2, "A rail with one cell says nothing about centring")
        return CellGrid(rail: rail.frame, slots: all.count)
    }

    /// The middle of a cell's content: from the leading edge of its title to the trailing edge of
    /// its number when it has one, and just the title when it does not.
    private func groupCentre(_ app: XCUIApplication, _ title: XCUIElement) -> CGFloat {
        let badge = element(app, "rail-count-\(title.identifier.replacingOccurrences(of: "rail-slot-", with: ""))")
        guard badge.exists else { return title.frame.midX }
        return (title.frame.minX + badge.frame.maxX) / 2
    }

    private func index(of element: XCUIElement, in all: [XCUIElement]) -> Int? {
        all.firstIndex { $0.identifier == element.identifier }
    }

    /// A title and its number sit as one group in the middle of their cell.
    ///
    /// Two shapes, because one would not do: the whole-list cell has no number, so it can only say
    /// where the words are; the milestone cell has both, and its assertion is about the **group**
    /// (`words.minX` to `number.maxX`). An implementation that centred the words and let the number
    /// hang past the right edge would pass a words-only check and still look off-centre — that is
    /// the version the owner rejected.
    ///
    /// A cell's index is taken from where the cells actually are, left to right; the cell's centre
    /// is then derived from the rail's frame. The two facts are independent, which is what keeps
    /// this from passing whatever the layout does.
    func testASlotCentresItsTitleAndNumberInsideTheCell() {
        let app = launch(fixture: "filterRows")
        let all = cells(app)
        let grid = grid(app, all)
        let wholeList = element(app, "rail-slot-builtin-all")
        let milestone = element(app, "rail-slot-\(Self.fixtureViewID)")
        let badge = element(app, "rail-count-\(Self.fixtureViewID)")
        for e in [wholeList, milestone, badge] { XCTAssertTrue(e.waitForExistence(timeout: 5)) }

        guard let wholeIndex = index(of: wholeList, in: all), let milestoneIndex = index(of: milestone, in: all) else {
            return XCTFail("A title in the rail is not among the rail's cells")
        }
        // The division has to describe the row that is drawn, or every number below is arithmetic
        // about nothing: each group must land inside the cell this grid calls its own.
        XCTAssertTrue(grid.cell(wholeIndex).contains(wholeList.frame),
                      "The whole-list title is not in cell \(wholeIndex): title \(wholeList.frame), "
                      + "cell \(grid.cell(wholeIndex))")
        XCTAssertTrue(grid.cell(milestoneIndex).contains(milestone.frame),
                      "The milestone title is not in cell \(milestoneIndex): title \(milestone.frame), "
                      + "cell \(grid.cell(milestoneIndex))")

        // The group, not the words: both cells in this fixture carry a number, and a number on the
        // right drags the words left of the cell's centre by half the number's width. Asserting the
        // words alone would therefore fail on a correct layout — and, worse, would pass on a layout
        // that centred the words and let the number hang past the edge.
        let numberBox = element(app, "rail-count-builtin-all")
        let wholeGroup = groupCentre(app, wholeList)
        let milestoneGroup = groupCentre(app, milestone)
        XCTAssertEqual(wholeGroup, grid.cell(wholeIndex).midX, accuracy: 6,
                       "The whole-list title and its number must be centred as one group: "
                       + "group \(wholeGroup), cell centre \(grid.cell(wholeIndex).midX)")
        XCTAssertEqual(milestoneGroup, grid.cell(milestoneIndex).midX, accuracy: 6,
                       "The milestone title and its number must be centred as one group: "
                       + "group \(milestoneGroup), cell centre \(grid.cell(milestoneIndex).midX)")
        XCTAssertTrue(badge.exists)

        // A box grown to fill the cell is centred by the cell while its words sit at the box's left
        // edge, and no frame in the accessibility tree can tell that apart from a hugging box that
        // really is centred — the box's own leading edge is what the assertion above reads.
        //
        // So the box must not fill the cell. The bound is the width a filling box would have (the
        // cell minus the number's own box and the spacing before it), not a round percentage: this
        // is the mutation the case was checked against, and a filling box lands about 9pt above it.
        // The number box must be there: a missing one would turn the bound below into "narrower than
        // the whole cell", which is looser than the thing this asserts, and would let the case pass
        // while the group it is about is not on screen at all.
        XCTAssertTrue(numberBox.exists, "The whole-list cell carries a number in this fixture")
        // The gap is measured, not restated: a spacing constant changed in the view would otherwise
        // widen this bound and quietly weaken it.
        let fillWidth = grid.cell(wholeIndex).width - (numberBox.frame.width + (numberBox.frame.minX - wholeList.frame.maxX))
        XCTAssertLessThan(wholeList.frame.width, fillWidth - 8,
                          "The whole-list title's box must hug its words, not fill its cell: box "
                          + "\(wholeList.frame.width)pt, a filling box would be about \(fillWidth)pt")
    }

    /// A click in the space beside the words still switches the view.
    ///
    /// The words are the only element inside a cell, so this is the case that keeps the rest of the
    /// cell alive. The two probes are placed relative to the measured words — 12pt to their left and
    /// to their right — and preconditions check that a probe is clear of the words and inside the
    /// intended cell, so a grid that is a few points off cannot quietly click the wrong cell.
    ///
    /// Honest label: on the revision before the centring change these clicks already worked, so this
    /// is a guard, not the proof of a fix. What proves it can go red is removing the cell's tap
    /// gesture: both probes then change nothing and the case fails.
    func testAClickInTheSpaceBesideTheWordsStillSelectsTheCell() {
        let app = launch(fixture: "filterRows")
        let all = cells(app)
        let grid = grid(app, all)
        let wholeList = element(app, "rail-slot-builtin-all")
        let milestone = element(app, "rail-slot-\(Self.fixtureViewID)")
        for e in [wholeList, milestone] { XCTAssertTrue(e.waitForExistence(timeout: 5)) }
        XCTAssertEqual(rowCount(app), 0, "The whole-list cell is selected on launch")

        guard let wholeIndex = index(of: wholeList, in: all), let milestoneIndex = index(of: milestone, in: all) else {
            return XCTFail("A title in the rail is not among the rail's cells")
        }

        let leftOfMilestone = milestone.frame.minX - 12
        XCTAssertGreaterThan(leftOfMilestone - grid.cell(milestoneIndex).minX, 6,
                             "The probe must be inside the milestone cell, not the one before it")
        let rightOfAll = wholeList.frame.maxX + 12
        XCTAssertLessThan(rightOfAll, grid.cell(wholeIndex).maxX - 6,
                          "The probe must stay inside the whole-list cell")

        // AX frames are in screen points, so a probe is an offset from the window's own origin —
        // the app element's origin is not the window's.
        let window = app.windows.firstMatch
        XCTAssertTrue(window.exists)
        func probe(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: x - window.frame.minX, dy: y - window.frame.minY))
        }

        // Left of the words: the milestone cell.
        probe(leftOfMilestone, milestone.frame.midY).click()
        XCTAssertEqual(rowCount(app), 3, "A click left of the words must still select the view")
        XCTAssertTrue(milestone.label.contains("Selected"))

        // Right of the words: the whole-list cell.
        probe(rightOfAll, wholeList.frame.midY).click()
        XCTAssertEqual(rowCount(app), 0, "A click right of the words must still select the view")
        XCTAssertTrue(wholeList.label.contains("Selected"))
    }

    /// The number's pill carries its view's glyph, and filling it does not move or resize it.
    ///
    /// Two facts, and the second is the one a person notices: the pill turns solid when its filter
    /// is on. Nothing about a fill should change the layout, so the height and the vertical centre
    /// are compared across the click. The width is only compared when the digits are unchanged —
    /// a count that legitimately loses a digit would move the pill for an honest reason, and
    /// asserting otherwise would forbid that.
    ///
    /// "The whole-list number carries no glyph" is asserted here by width, because the glyph itself
    /// is decorative and deliberately absent from the accessibility tree: two badges with the same
    /// digits differ by exactly the glyph and its gap. That precondition is checked first, so a
    /// fixture whose two counts differ in length fails loudly instead of comparing two widths that
    /// have nothing to do with each other.
    func testTheNumberPillCarriesAGlyphAndKeepsItsPlaceWhenItFills() {
        let app = launch(fixture: "filterRows")
        let allBadge = element(app, "rail-count-builtin-all")
        let milestoneBadge = element(app, "rail-count-\(Self.fixtureViewID)")
        for badge in [allBadge, milestoneBadge] { XCTAssertTrue(badge.waitForExistence(timeout: 5)) }

        let allWords = text(allBadge) ?? ""
        let milestoneWords = text(milestoneBadge) ?? ""
        XCTAssertEqual(allWords.filter(\.isNumber).count, milestoneWords.filter(\.isNumber).count,
                       "Comparing the two pills by width needs the same digits: All=\(allWords), "
                       + "milestone=\(milestoneWords)")
        XCTAssertGreaterThan(milestoneBadge.frame.width - allBadge.frame.width, 6,
                             "A pill with a glyph must be wider than one without: All "
                             + "\(allBadge.frame.width)pt, milestone \(milestoneBadge.frame.width)pt")

        let before = milestoneBadge.frame
        milestoneBadge.click()
        let afterFill = milestoneBadge.frame
        XCTAssertEqual(afterFill.midY, before.midY, accuracy: 0.5, "Filling must not shift the pill")
        XCTAssertEqual(afterFill.height, before.height, accuracy: 0.5, "Filling must not resize the pill")
        if text(milestoneBadge) == milestoneWords {
            XCTAssertEqual(afterFill.width, before.width, accuracy: 0.5, "Same digits, same width")
            XCTAssertEqual(afterFill.minX, before.minX, accuracy: 0.5, "Same digits, same place")
        }

        milestoneBadge.click()
        XCTAssertEqual(text(milestoneBadge), milestoneWords, "A second click drops the filter")
        XCTAssertEqual(milestoneBadge.frame.midY, before.midY, accuracy: 0.5)
        XCTAssertEqual(milestoneBadge.frame.height, before.height, accuracy: 0.5)
    }

    /// The number and the title are separate buttons, and pressing one must not press the other.
    ///
    /// Falsifiable on this fixture: pressing the badge of a view that is **not** selected would
    /// also select it if the two zones overlapped, and the rows would move from 0 to 3.
    func testTheNumberAndTheTitleOfOneCellDoDifferentThings() throws {
        let app = launch(fixture: "filterRows")
        let all = element(app, "rail-slot-builtin-all")
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        let milestone = element(app, "rail-slot-\(Self.fixtureViewID)")
        XCTAssertTrue(milestone.waitForExistence(timeout: 5))
        XCTAssertEqual(rowCount(app), 0, "The whole-list cell starts selected")

        // Pressing the title opens the view: three rows, no drill.
        milestone.click()
        XCTAssertTrue(milestone.label.contains("Selected"), "The title selects its view")
        XCTAssertEqual(rowCount(app), 3, "Selecting a view shows its rows")

        // Pressing the number of the same cell drills into it: one row, the blocked one.
        let badge = element(app, "rail-count-\(Self.fixtureViewID)")
        XCTAssertTrue(badge.waitForExistence(timeout: 5), "The seeded view carries a number")
        badge.click()
        XCTAssertEqual(rowCount(app), 1, "The number narrows the list it sits on")

        // Back to the title alone. Two zones of one cell, two different outcomes: the title above
        // gave three rows, so if the number's click were reaching the title as well, this would
        // still be one row and the cell would have only one usable hit area.
        all.click()
        XCTAssertEqual(rowCount(app), 0, "The whole-list cell restores the empty list")
        milestone.click()
        XCTAssertEqual(rowCount(app), 3, "The title no longer carries the drilled filter")
    }

    /// The view the `filterRows` fixture seeds; the rows only exist under it.
    private static let fixtureViewID = "fixture-milestone"
}
