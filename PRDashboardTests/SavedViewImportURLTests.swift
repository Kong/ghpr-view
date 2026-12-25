import XCTest
@testable import PRDashboard

/// Browser prefill import: strict URL validation, round-trippable encoding, and a one-shot
/// Settings request that only ever fills a draft (Save writes, Cancel writes nothing).
@MainActor
final class SavedViewImportURLTests: XCTestCase {

    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("view-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private func parse(_ string: String) -> Result<SavedViewImportPrefill, SavedViewImportURLError> {
        guard let url = URL(string: string) else { return .failure(.malformedURL) }
        return SavedViewImportURL.parse(url)
    }

    // MARK: - URL parsing

    func testParsesPullSearchWithEncodedQuery() {
        let query = #"is:pr is:open label:"good first issue" author:octocat a+b & #1 中文"#
        let url = SavedViewImportURL.makeURL(
            source: .githubPullSearch,
            repository: "SampleOrg/sampleorg",
            query: query
        )!
        XCTAssertEqual(
            SavedViewImportURL.parse(url),
            .success(.search(query: query, repository: "SampleOrg/sampleorg"))
        )
        XCTAssertEqual(url.scheme, "ghpr")
        XCTAssertEqual(url.host, "view")
        XCTAssertEqual(url.path, "/import")
        XCTAssertTrue(url.absoluteString.contains("a+b"), "a literal plus stays a plus")
        XCTAssertTrue(url.absoluteString.contains("%20"), "spaces are %20, never form-encoded plus signs")
    }

    func testParsesPullSearchWithoutRepository() {
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=is%3Apr%20is%3Aopen"),
            .success(.search(query: "is:pr is:open", repository: nil))
        )
    }

    func testParsesMilestoneNumber() {
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-milestone&repository=SampleOrg%2Fsampleorg&milestone=42"),
            .success(.milestone(repository: "SampleOrg/sampleorg", number: 42))
        )
        XCTAssertEqual(
            parse("GHPR://VIEW/IMPORT?SOURCE=github-milestone&repository=SampleOrg/sampleorg&milestone=42"),
            .success(.milestone(repository: "SampleOrg/sampleorg", number: 42)),
            "scheme, host and path are compared case-insensitively"
        )
    }

    func testRejectsUnknownSourceAndRoute() {
        XCTAssertEqual(
            parse("https://github.com/view/import?source=github-pull-search&query=is%3Apr"),
            .failure(.unsupportedScheme)
        )
        XCTAssertEqual(
            parse("ghpr://show?repository=SampleOrg/sampleorg&number=1"),
            .failure(.unsupportedRoute)
        )
        XCTAssertEqual(
            parse("ghpr://view/import/extra?source=github-pull-search&query=is%3Apr"),
            .failure(.unsupportedRoute)
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-issues&query=is%3Apr"),
            .failure(.unsupportedSource("github-issues"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?query=is%3Apr"),
            .failure(.missingSource)
        )
    }

    func testRejectsMissingOrInvalidParameters() {
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search"),
            .failure(.missingParameter("query"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=%20%20"),
            .failure(.missingParameter("query"))
        )
        // Control characters are refused in the raw value: a leading newline or trailing tab is
        // not whitespace to trim away and forgive.
        for raw in ["%20%20%0A", "%0Ais%3Apr", "is%3Apr%09", "is%3Apr%0D%0A", "is%3A%7Fpr"] {
            XCTAssertEqual(
                parse("ghpr://view/import?source=github-pull-search&query=\(raw)"),
                .failure(.invalidParameter("query")),
                "query=\(raw) carries a control character"
            )
        }
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=is%3Apr&repository=not-a-repo"),
            .failure(.invalidParameter("repository"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=is%3Apr&milestone=42"),
            .failure(.invalidParameter("milestone"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=a%0Ab"),
            .failure(.invalidParameter("query")),
            "a saved search is one line"
        )
        let longQuery = String(repeating: "a", count: SavedViewImportURL.maximumQueryLength + 1)
        XCTAssertEqual(
            SavedViewImportURL.parse(
                URL(string: "ghpr://view/import?source=github-pull-search&query=\(longQuery)")!
            ),
            .failure(.queryTooLong(SavedViewImportURL.maximumQueryLength))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-milestone&milestone=42"),
            .failure(.missingParameter("repository"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-milestone&repository=SampleOrg/sampleorg"),
            .failure(.missingParameter("milestone"))
        )
        for bad in ["0", "01", "-1", "1.5", "abc", "99999999999999999999999"] {
            let result = parse("ghpr://view/import?source=github-milestone&repository=SampleOrg/sampleorg&milestone=\(bad)")
            XCTAssertNotNil(result.failure, "milestone=\(bad) must be rejected")
        }
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-milestone&repository=SampleOrg/sampleorg&milestone=42&query=is%3Apr"),
            .failure(.invalidParameter("query"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=a&query=b"),
            .failure(.duplicateParameter("query"))
        )
        XCTAssertEqual(
            parse("ghpr://view/import?source=github-pull-search&query=is%3Apr&repository=a/b/c"),
            .failure(.invalidParameter("repository"))
        )
    }

    // MARK: - Repository scope for a saved search

    func testSearchQueryKeepsThePageRepositoryScope() {
        XCTAssertEqual(
            SavedViewImportURL.searchQuery("is:open label:bug", repository: "SampleOrg/sample-dashboard"),
            "repo:SampleOrg/sample-dashboard is:open label:bug"
        )
        XCTAssertEqual(
            SavedViewImportURL.searchQuery("is:open", repository: nil),
            "is:open",
            "a link without a repository has no page scope to keep"
        )
        XCTAssertEqual(
            SavedViewImportURL.searchQuery(#"is:pr label:"good first issue""#, repository: "SampleOrg/sampleorg"),
            #"repo:SampleOrg/sampleorg is:pr label:"good first issue""#
        )
    }

    func testSearchQueryLeavesAnExplicitRepositoryQualifierAlone() {
        XCTAssertEqual(
            SavedViewImportURL.searchQuery("is:open repo:SampleOrg/sampleorg", repository: "SampleOrg/sample-dashboard"),
            "is:open repo:SampleOrg/sampleorg",
            "GitHub ORs several repo: qualifiers, so adding one would widen the view past the page"
        )
        XCTAssertEqual(
            SavedViewImportURL.searchQuery(#"REPO:"SampleOrg/sampleorg" is:open"#, repository: "SampleOrg/sample-dashboard"),
            #"REPO:"SampleOrg/sampleorg" is:open"#
        )
        XCTAssertEqual(
            SavedViewImportURL.searchQuery(#"is:open "repo:not-a-qualifier""#, repository: "SampleOrg/sampleorg"),
            #"repo:SampleOrg/sampleorg is:open "repo:not-a-qualifier""#,
            "a quoted phrase is text, not a repository qualifier"
        )
        XCTAssertEqual(
            SavedViewImportURL.searchQuery("is:open -repo:SampleOrg/sampleorg", repository: "SampleOrg/sample-dashboard"),
            "repo:SampleOrg/sample-dashboard is:open -repo:SampleOrg/sampleorg",
            "excluding a repository does not scope the search to the page's repository"
        )
    }

    // MARK: - Settings request lifecycle

    private func seedStore() throws -> ProfileStore {
        let store = ProfileStore(directory: directory, clock: { self.now })
        _ = try store.applyProfiles(
            ProfilesDocument(
                activeProfileID: "p1",
                profiles: [
                    Profile(id: "p1", name: "One", kind: .personal),
                    Profile(id: "p2", name: "Two", kind: .personal),
                ]
            ),
            expectedRevision: 0
        )
        return store
    }

    private func navigation(for store: ProfileStore) -> SettingsNavigation {
        let navigation = SettingsNavigation()
        navigation.profileExists = { store.snapshot().document.profile(id: $0) != nil }
        navigation.activeProfileID = { store.snapshot().document.activeProfileID }
        return navigation
    }

    private func viewsModel(
        store: ProfileStore,
        pinnedTo profileID: String? = "p1",
        resolver: @escaping SettingsViewsModel.MilestoneResolver = { repo, _ in
            .success("\(repo) resolved")
        }
    ) -> SettingsViewsModel {
        SettingsViewsModel(
            store: ProfileViewsStore(store: store, profileID: { profileID }),
            milestoneResolver: resolver
        )
    }

    private func customViews(in store: ProfileStore, profileID: String = "p1") -> [SavedViewDefinition] {
        (store.snapshot().document.profile(id: profileID)?.views ?? []).filter { !$0.isBuiltin }
    }

    func testViewImportRequestKeepsTheNewestOneShot() {
        let navigation = SettingsNavigation()
        let first = navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:pr is:open", repository: nil)
        )
        let second = navigation.requestViewImport(
            profileID: "p1",
            prefill: .milestone(repository: "SampleOrg/sampleorg", number: 42)
        )
        XCTAssertEqual(navigation.pendingViewImport, second)
        navigation.consumeViewImport(first)
        XCTAssertEqual(navigation.pendingViewImport, second, "an older window cannot clear a newer request")
        navigation.consumeViewImport(second)
        XCTAssertNil(navigation.pendingViewImport)
    }

    func testSearchPrefillOpensADraftAndCancelWritesNothing() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        let query = #"is:pr is:open label:"good first issue""#
        navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: query, repository: "SampleOrg/sampleorg")
        )

        let outcome = SavedViewsImportHandler.handle(navigation, model: model)
        XCTAssertEqual(outcome, .applied(profileID: "p1"))
        XCTAssertNil(navigation.pendingViewImport)
        XCTAssertEqual(model.editor?.kind, .search)
        XCTAssertEqual(model.editor?.query, "repo:SampleOrg/sampleorg \(query)", "the page's repository scope comes along")
        XCTAssertEqual(model.editor?.name, "GitHub Search")
        XCTAssertTrue(customViews(in: store).isEmpty, "opening the editor must not write")

        model.cancelEditing()
        XCTAssertNil(model.editor)
        XCTAssertTrue(customViews(in: store).isEmpty, "cancelling must not write")
    }

    func testImportIsNotAppliedWhileAnotherSettingsTabIsShowing() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        navigation.tab = .general
        let request = navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:open", repository: "SampleOrg/sampleorg")
        )

        let outcome = SavedViewsImportHandler.handle(navigation, model: model, tab: navigation.tab)
        XCTAssertEqual(outcome, .notOnProfiles)
        XCTAssertNil(model.editor, "no hidden editor draft may be created on General")
        XCTAssertFalse(model.hasUnsavedWork)
        XCTAssertEqual(navigation.pendingViewImport, request, "the import waits until Profiles is showing")
        XCTAssertTrue(customViews(in: store).isEmpty, "nothing was written")

        navigation.tab = .profiles
        XCTAssertEqual(
            SavedViewsImportHandler.handle(navigation, model: model, tab: navigation.tab),
            .applied(profileID: "p1")
        )
        XCTAssertEqual(model.editor?.query, "repo:SampleOrg/sampleorg is:open")
    }

    func testSearchPrefillSavesOnlyAfterCommitAndSave() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        let query = "is:pr is:open review-requested:@me"
        navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: query, repository: "SampleOrg/sampleorg")
        )
        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .applied(profileID: "p1"))

        model.commitEditing()
        XCTAssertNil(model.editor)
        XCTAssertTrue(customViews(in: store).isEmpty, "commit only touches the draft")

        model.save()
        let written = customViews(in: store)
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first?.kind, .search)
        XCTAssertEqual(written.first?.source.query, "repo:SampleOrg/sampleorg \(query)")
        XCTAssertEqual(written.first?.name, "GitHub Search")
        XCTAssertEqual(written.first?.notifications.mode, .off, "a new view never starts notifying")
    }

    func testSearchPrefillKeepsAnExplicitRepositoryQualifierUnchanged() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:open repo:SampleOrg/sampleorg", repository: "SampleOrg/sample-dashboard")
        )
        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .applied(profileID: "p1"))
        XCTAssertEqual(model.editor?.query, "is:open repo:SampleOrg/sampleorg")
    }

    func testSearchPrefillWithoutRepositoryLeavesTheQueryAsTyped() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:open label:bug", repository: nil)
        )
        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .applied(profileID: "p1"))
        XCTAssertEqual(model.editor?.query, "is:open label:bug")
    }

    func testMilestonePrefillResolvesTitleByNumberBeforeSaving() async throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        var requested: [(String, Int)] = []
        let model = viewsModel(store: store, resolver: { repo, number in
            requested.append((repo, number))
            return .success("3.10")
        })
        navigation.requestViewImport(
            profileID: "p1",
            prefill: .milestone(repository: "SampleOrg/sampleorg", number: 42)
        )
        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .applied(profileID: "p1"))
        XCTAssertEqual(model.editor?.kind, .milestone)
        XCTAssertEqual(model.editor?.milestoneRepo, "SampleOrg/sampleorg")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "42")
        XCTAssertEqual(model.editor?.name, "Milestone #42")

        for _ in 0..<50 where model.editor?.milestoneTitle != "3.10" {
            await Task.yield()
        }
        XCTAssertEqual(model.editor?.milestoneTitle, "3.10")
        XCTAssertEqual(model.editor?.milestoneNumber, 42)
        XCTAssertEqual(requested.first?.0, "SampleOrg/sampleorg")
        XCTAssertEqual(requested.first?.1, 42)
        XCTAssertTrue(customViews(in: store).isEmpty, "resolution must not write")

        model.commitEditing()
        model.save()
        let written = customViews(in: store)
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first?.kind, .milestone)
        XCTAssertEqual(written.first?.source.milestone?.repo, "SampleOrg/sampleorg")
        XCTAssertEqual(written.first?.source.milestone?.title, "3.10")
        XCTAssertEqual(written.first?.source.milestone?.number, 42)
    }

    func testImportRefusesToReplaceAnOpenEditor() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        model.beginNewView(kind: .search)
        model.editor?.query = "draft in progress"
        let request = navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:pr is:open", repository: nil)
        )

        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .editorBusy)
        XCTAssertEqual(model.editor?.query, "draft in progress", "unsaved typing is not replaced")
        XCTAssertNil(navigation.pendingViewImport)
        XCTAssertTrue(customViews(in: store).isEmpty)
        XCTAssertNotNil(request)
    }

    func testImportForAnotherProfileIsReportedAndDropped() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store, pinnedTo: "p1")
        navigation.requestViewImport(
            profileID: "p2",
            prefill: .search(query: "is:pr is:open", repository: nil)
        )
        let outcome = SavedViewsImportHandler.handle(navigation, model: model)
        XCTAssertEqual(outcome, .profileMismatch(editingProfileID: "p1"))
        XCTAssertNil(model.editor)
        XCTAssertNil(navigation.pendingViewImport)
        XCTAssertTrue(customViews(in: store, profileID: "p1").isEmpty)
        XCTAssertTrue(customViews(in: store, profileID: "p2").isEmpty)
    }

    func testImportForRemovedProfileIsDropped() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        navigation.requestViewImport(
            profileID: "gone",
            prefill: .search(query: "is:pr is:open", repository: nil)
        )
        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .profileRemoved(profileID: "gone"))
        XCTAssertNil(model.editor)
        XCTAssertNil(navigation.pendingViewImport)
        XCTAssertTrue(customViews(in: store).isEmpty)
    }

    func testRepeatedImportUsesAFreeName() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let model = viewsModel(store: store)
        navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:pr is:open a", repository: nil)
        )
        _ = SavedViewsImportHandler.handle(navigation, model: model)
        model.commitEditing()
        model.save()

        navigation.requestViewImport(
            profileID: "p1",
            prefill: .search(query: "is:pr is:open b", repository: nil)
        )
        XCTAssertEqual(SavedViewsImportHandler.handle(navigation, model: model), .applied(profileID: "p1"))
        XCTAssertEqual(model.editor?.name, "GitHub Search 2")
        model.commitEditing()
        model.save()
        XCTAssertEqual(customViews(in: store).map(\.id).sorted(), ["github-search", "github-search-2"])
    }

    // MARK: - Route, tab and window lifecycle

    /// A link does not set the tab itself. It asks for the existing profile settings route (so the
    /// window's dirty-draft guard runs), pins the active profile, and carries the prefill with it.
    func testImportTravelsWithTheProfileRouteAndKeepsTheTab() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let url = try XCTUnwrap(SavedViewImportURL.makeURL(
            source: .githubPullSearch, repository: "SampleOrg/sampleorg", query: "is:open"
        ))

        let outcome = SavedViewImportRouting.request(url, navigation: navigation, snapshot: store.snapshot())
        guard case .requested(let profileID, let route, let viewImport) = outcome else {
            return XCTFail("a valid link must request a route, got \(outcome)")
        }
        XCTAssertEqual(profileID, "p1")
        XCTAssertEqual(route.route.intent, .editViews)
        XCTAssertEqual(route.route.profileID, "p1")
        XCTAssertEqual(route.route.section, .viewsAndMenuBar)
        XCTAssertEqual(viewImport.profileID, "p1")
        XCTAssertEqual(viewImport.prefill, .search(query: "is:open", repository: "SampleOrg/sampleorg"))
        XCTAssertEqual(viewImport.routeSerial, route.serial, "the import belongs to the route it travelled with")
        XCTAssertEqual(navigation.pendingProfileSettingsRoute, route)
        XCTAssertEqual(navigation.pendingViewImport, viewImport)
        XCTAssertEqual(navigation.tab, .general, "the tab is left to the route guard, never set by the link")
    }

    func testInvalidImportURLRequestsNothingAndLeavesTheTabAlone() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let url = try XCTUnwrap(SavedViewImportURL.makeURL(
            source: .githubPullSearch, query: "is:open", milestone: 42
        ))

        XCTAssertEqual(
            SavedViewImportRouting.request(url, navigation: navigation, snapshot: store.snapshot()),
            .ignored(.invalidParameter("milestone"))
        )
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingViewImport)
        XCTAssertEqual(navigation.tab, .general)
    }

    func testImportForAMissingActiveProfileRequestsNothing() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        var snapshot = store.snapshot()
        snapshot.document.activeProfileID = "gone"
        let url = try XCTUnwrap(SavedViewImportURL.makeURL(source: .githubPullSearch, query: "is:open"))

        XCTAssertEqual(
            SavedViewImportRouting.request(url, navigation: navigation, snapshot: snapshot),
            .noActiveProfile
        )
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingViewImport)
        XCTAssertEqual(navigation.tab, .general)
    }

    func testCancellingOrClosingClearsTheRouteAndItsImport() throws {
        let store = try seedStore()
        let navigation = navigation(for: store)
        let url = try XCTUnwrap(SavedViewImportURL.makeURL(source: .githubPullSearch, query: "is:open"))

        guard case .requested(_, let route, _) = SavedViewImportRouting.request(
            url, navigation: navigation, snapshot: store.snapshot()
        ) else {
            return XCTFail("expected a request")
        }
        navigation.cancelProfileSettingsRoute(route)
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingViewImport)

        // Window close: nothing may stay behind to pop up on the next Settings open.
        guard case .requested = SavedViewImportRouting.request(
            url, navigation: navigation, snapshot: store.snapshot()
        ) else {
            return XCTFail("expected a request")
        }
        XCTAssertNotNil(navigation.pendingViewImport)
        navigation.cancelPendingProfileSettingsRoute()
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingViewImport)

        // A standalone request (no route) is cleared by the same window-level cancel.
        _ = navigation.requestViewImport(profileID: "p1", prefill: .search(query: "is:open", repository: nil))
        navigation.cancelPendingViewImport()
        XCTAssertNil(navigation.pendingViewImport)
    }

    func testAnOlderAttemptCannotClearTheNewerRouteOrItsImport() throws {
        let navigation = SettingsNavigation()
        let firstRoute = navigation.requestProfileSettingsRoute(ProfileSettingsRoute(
            intent: .editViews, profileID: "p1", section: .viewsAndMenuBar, recommendedPreset: nil
        ))
        let firstImport = navigation.requestViewImport(
            profileID: "p1", prefill: .search(query: "first", repository: nil)
        )
        XCTAssertEqual(firstImport.routeSerial, firstRoute.serial)

        // A new route replaces the old one, and the old attempt's import goes with it.
        let secondRoute = navigation.requestProfileSettingsRoute(ProfileSettingsRoute(
            intent: .editViews, profileID: "p1", section: .viewsAndMenuBar, recommendedPreset: nil
        ))
        XCTAssertNil(navigation.pendingViewImport, "the replaced route takes its import with it")
        let secondImport = navigation.requestViewImport(
            profileID: "p1", prefill: .search(query: "second", repository: nil)
        )
        XCTAssertEqual(secondImport.routeSerial, secondRoute.serial)

        // An answer to the superseded dialog must not cancel the newer attempt.
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(firstRoute, owner: .workspacePages, answer: .cancel),
            .superseded
        )
        XCTAssertEqual(navigation.pendingProfileSettingsRoute, secondRoute)
        XCTAssertEqual(navigation.pendingViewImport, secondImport)

        // Cancelling the current route still clears both.
        XCTAssertEqual(
            navigation.answerProfileSettingsRoute(secondRoute, owner: .workspacePages, answer: .cancel),
            .cancelled
        )
        XCTAssertNil(navigation.pendingProfileSettingsRoute)
        XCTAssertNil(navigation.pendingViewImport)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
