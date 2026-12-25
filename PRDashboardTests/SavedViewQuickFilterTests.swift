import XCTest
@testable import PRDashboard

/// The Quick Filter: a value type that narrows rows and nothing else.
final class SavedViewQuickFilterTests: XCTestCase {

    private func matches(
        _ filter: SavedViewQuickFilter,
        repository: String = "sampleorg/sampleorg",
        number: Int = 42,
        title: String = "fix: improve the thing",
        authorLogin: String? = "alice",
        stageRaw: String = PRStage.inReview.rawValue,
        actorRaw: String = NextActor.reviewer.rawValue,
        blocking: Bool = true,
        mergedAt: Date? = nil
    ) -> Bool {
        filter.matches(
            repository: repository,
            number: number,
            title: title,
            authorLogin: authorLogin,
            stageRaw: stageRaw,
            actorRaw: actorRaw,
            hasBlockingBlocker: blocking,
            mergedAt: mergedAt
        )
    }

    // MARK: - Emptiness

    func testAnEmptyFilterIsNeitherActiveNorStored() {
        let filter = SavedViewQuickFilter()

        XCTAssertTrue(filter.isEmpty)
        XCTAssertFalse(filter.isActive)
        XCTAssertTrue(matches(filter))
    }

    func testWhitespaceOnlyTextDoesNotCountAsAFilter() {
        let filter = SavedViewQuickFilter(text: " \n\t ")

        XCTAssertTrue(filter.isEmpty)
        XCTAssertFalse(filter.isActive)
        XCTAssertEqual(filter.trimmedText, "")
        XCTAssertTrue(matches(filter))
    }

    func testClearingRestoresTheEmptyValue() {
        var filter = SavedViewQuickFilter(text: "x", stages: ["ready"], onlyBlocking: true)
        filter.clear()

        XCTAssertEqual(filter, SavedViewQuickFilter())
    }

    // MARK: - Merged rows

    func testMergedRowsAreHiddenUnlessTheFilterAsksForThem() {
        let merged = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertFalse(matches(SavedViewQuickFilter(), mergedAt: merged))
        XCTAssertTrue(matches(SavedViewQuickFilter(includeMerged: true), mergedAt: merged))
    }

    func testAskingForMergedRowsIsARealSettingNotAnEmptyFilter() {
        let filter = SavedViewQuickFilter(includeMerged: true)

        XCTAssertFalse(filter.isEmpty)
        XCTAssertTrue(filter.isActive)
    }

    // MARK: - Stage and actor

    func testAStageSetMatchesOnlyThoseRawValues() {
        let filter = SavedViewQuickFilter(stages: [PRStage.ready.rawValue])

        XCTAssertTrue(matches(filter, stageRaw: PRStage.ready.rawValue))
        XCTAssertFalse(matches(filter, stageRaw: PRStage.blocked.rawValue))
    }

    func testAnUnknownStageFromANewerBuildIsStillFilterable() {
        let filter = SavedViewQuickFilter(stages: ["brand_new_stage"])

        XCTAssertTrue(matches(filter, stageRaw: "brand_new_stage"))
        XCTAssertFalse(matches(filter, stageRaw: PRStage.ready.rawValue))
    }

    func testAnActorSetMatchesOnlyThoseRawValues() {
        let filter = SavedViewQuickFilter(actors: [NextActor.me.rawValue])

        XCTAssertTrue(matches(filter, actorRaw: NextActor.me.rawValue))
        XCTAssertFalse(matches(filter, actorRaw: NextActor.author.rawValue))
    }

    // MARK: - Blocking

    func testOnlyBlockingExcludesRowsWithoutABlockingBlocker() {
        let filter = SavedViewQuickFilter(onlyBlocking: true)

        XCTAssertTrue(matches(filter, blocking: true))
        XCTAssertFalse(matches(filter, blocking: false))
    }

    // MARK: - Text

    func testTextMatchesTitleAuthorAndAddress() {
        XCTAssertTrue(matches(SavedViewQuickFilter(text: "IMPROVE"), title: "fix: improve the thing"))
        XCTAssertTrue(matches(SavedViewQuickFilter(text: "alice"), authorLogin: "alice"))
        XCTAssertTrue(matches(SavedViewQuickFilter(text: "sampleorg/sampleorg#42")))
        XCTAssertFalse(matches(SavedViewQuickFilter(text: "zzz")))
    }

    func testABareNumberMatchesThePRNumberExactlyRatherThanAsASubstring() {
        XCTAssertTrue(matches(SavedViewQuickFilter(text: "42"), number: 42, title: "no digits here"))
        // "4" must not match 42 by substring.
        XCTAssertFalse(matches(SavedViewQuickFilter(text: "4"), number: 42, title: "no digits here"))
        // …but it does match the number 4.
        XCTAssertTrue(matches(SavedViewQuickFilter(text: "4"), number: 4, title: "no digits here"))
    }

    func testARowWithoutAnAuthorIsNotMatchedByTextThatOnlyTheAuthorWouldSatisfy() {
        XCTAssertFalse(matches(SavedViewQuickFilter(text: "alice"), authorLogin: nil))
    }

    func testEveryClauseMustPass() {
        let filter = SavedViewQuickFilter(
            text: "improve",
            stages: [PRStage.inReview.rawValue],
            actors: [NextActor.reviewer.rawValue],
            onlyBlocking: true
        )

        XCTAssertTrue(matches(filter))
        XCTAssertFalse(matches(filter, stageRaw: PRStage.ready.rawValue))
        XCTAssertFalse(matches(filter, actorRaw: NextActor.me.rawValue))
        XCTAssertFalse(matches(filter, blocking: false))
        XCTAssertFalse(matches(filter, title: "unrelated"))
    }

    // MARK: - Picker options

    func testOptionsUnionTheRowsWithValuesTheFilterAlreadyNames() {
        let filter = SavedViewQuickFilter(stages: ["from_other_surface"], actors: ["gone_actor"])

        XCTAssertEqual(filter.stageOptions(in: ["ready", "ready", "blocked"]), ["blocked", "from_other_surface", "ready"])
        XCTAssertEqual(filter.actorOptions(in: ["me"]), ["gone_actor", "me"])
    }

    func testOptionsOfAnEmptyCatalogAndEmptyFilterAreEmpty() {
        XCTAssertEqual(SavedViewQuickFilter().stageOptions(in: []), [])
    }
}
