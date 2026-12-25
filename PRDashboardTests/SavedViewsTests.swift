import XCTest
@testable import PRDashboard

private func tractEmitSlotReading(
    _ scope: TractEvidenceScope,
    event: String = "slot.reading",
    slot: String,
    reading: SlotReading?
) {
    scope.emit(event, [
        "slot": slot,
        "count": reading?.count.map { NSNumber(value: $0) } ?? NSNull(),
        "coverage": reading?.coverage == .known ? "known" : "incomplete",
        "counted_identities": NSNumber(value: reading?.countedIdentities.count ?? 0),
        "filter_identities": NSNumber(value: reading?.filterIdentities.count ?? 0),
    ])
}

private func tractEmitRailItem(_ scope: TractEvidenceScope, event: String = "reviews.rail", item: SavedViewsRailItem?) {
    if let text = item?.countText {
        scope.emit(event, ["count_text": text])
    } else {
        scope.emit(event, ["count_text": NSNull()])
    }
}

final class SavedViewsTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-views-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func store() -> SavedViewsStore {
        SavedViewsStore(directory: directory)
    }

    private var fileURL: URL { directory.appendingPathComponent("views.json") }

    private func writeRaw(_ json: String) throws {
        try Data(json.utf8).write(to: fileURL)
    }

    private func search(id: String, name: String = "视图", pinned: Bool = false) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id,
            name: name,
            kind: .search,
            source: SavedViewSource(query: "org:SampleOrg is:pr is:open"),
            display: ViewDisplay(pinned: pinned)
        )
    }

    // MARK: - First launch and defaults

    func testViewBlockersOnlySuppressSignalsTheNativeRowAlreadyShows() {
        func blocker(_ kind: BlockerKind, blocking: Bool = true) -> SavedViewAPIBlocker {
            SavedViewAPIBlocker(kind: kind.rawValue, isBlocking: blocking, severity: 1, count: nil, since: nil)
        }
        let blockers = [blocker(.mergeConflict), blocker(.ciFailed), blocker(.stale), blocker(.stale),
                        blocker(.unassignedReview), blocker(.ciPending, blocking: false)]
        XCTAssertEqual(SavedViewBlockerSignals.visibleBlockers(blockers, hasNativeConflict: true,
                       hasNativeCIFailure: true).map(\.kind),
                       [BlockerKind.stale.rawValue, BlockerKind.unassignedReview.rawValue])
        XCTAssertEqual(SavedViewBlockerSignals.visibleBlockers(blockers, hasNativeConflict: false,
                       hasNativeCIFailure: false).map(\.kind),
                       [BlockerKind.mergeConflict, .ciFailed, .stale, .unassignedReview].map(\.rawValue))
    }

    func testBuiltinTitlesComeFromLocalizationKeys() {
        let load = store().load()
        for view in load.document.views {
            XCTAssertNotNil(view.titleKey, "\(view.id) needs a stable title key")
        }
        XCTAssertEqual(load.document.view(id: BuiltinViews.authoredID)?.titleKey, "savedViews.builtin.authored")
        XCTAssertNil(search(id: "custom").titleKey)
    }

    func testFirstLaunchCreatesBuiltinsInOrder() {
        let load = store().load()
        XCTAssertNil(load.problem)
        XCTAssertFalse(load.isReadOnly)
        XCTAssertEqual(load.document.views.map(\.id), BuiltinViews.orderedIDs)
        XCTAssertTrue(load.document.views.allSatisfy { $0.kind == .builtin })
        XCTAssertNil(load.document.badgePolicy, "no policy keeps today's inbox badge behaviour")
        XCTAssertFalse(load.document.isAggregatingBadge)
        XCTAssertTrue(load.diagnostics.isEmpty)
    }

    func testPartiallyConfiguredViewFillsDefaults() throws {
        try writeRaw("""
        {
          "version": 1,
          "views": [
            { "id": "mine", "name": "我的视图", "kind": "search", "source": { "query": "is:pr is:open" } },
            { "id": "ms", "name": "发版", "kind": "milestone", "source": { "milestone": { "repo": "SampleOrg/sampleorg", "title": "3.10.0" } } }
          ]
        }
        """)
        let load = store().load()
        XCTAssertNil(load.problem)
        let view = try XCTUnwrap(load.document.view(id: "mine"))
        XCTAssertEqual(view.display.groupBy, .blocker)
        XCTAssertEqual(view.display.sortBy, .blockerSeverity)
        XCTAssertFalse(view.display.pinned)
        XCTAssertTrue(view.display.defaultQuickFilters.isEmpty)
        XCTAssertEqual(view.refreshPolicy.mode, .onDemand)
        XCTAssertEqual(view.refreshPolicy.intervalSeconds, 300)
        XCTAssertEqual(view.refreshPolicy.maxItems, 50)
        XCTAssertEqual(view.notifications.mode, .off)
        XCTAssertEqual(view.scope, .personal)
        XCTAssertTrue(view.blockerRules.isEmpty)
        XCTAssertEqual(view.resolvedRules(), BlockerRules())

        let milestone = try XCTUnwrap(load.document.view(id: "ms")?.source.milestone)
        XCTAssertTrue(milestone.includeMerged)
        XCTAssertNil(milestone.number)
    }

    func testExplicitValuesSurviveAReload() throws {
        // `staleHours: 48` and `ignoreBotOnlyThreads: true` equal their defaults on
        // purpose: writing them here proves a deliberate choice is not folded back into
        // "not configured" by the round trip.
        var view = search(id: "explicit")
        view.blockerRules = ViewBlockerRules(
            staleHours: 48,
            excludeWeekendsForStaleness: false,
            ignoreBotOnlyThreads: true
        )
        view.notifications = ViewNotificationSettings(mode: .digest, triggers: [.ciFailed])
        let first = store()
        try first.mutate { document in
            document.views.append(view)
        }

        let reloaded = store().load()
        let restored = try XCTUnwrap(reloaded.document.view(id: "explicit"))
        XCTAssertEqual(restored, view)
        XCTAssertEqual(restored.blockerRules.staleHours, 48)
        XCTAssertEqual(restored.blockerRules.excludeWeekendsForStaleness, false)
        XCTAssertEqual(restored.resolvedRules().staleHours, 48)
        XCTAssertFalse(restored.resolvedRules().excludeWeekendsForStaleness)
    }

    // MARK: - Malformed and future files

    func testDuplicateIdentifiersKeepTheFirstEntry() throws {
        try writeRaw("""
        {
          "version": 1,
          "views": [
            { "id": "dup", "name": "第一条", "kind": "search", "source": { "query": "is:pr" } },
            { "id": "dup", "name": "第二条", "kind": "search", "source": { "query": "is:pr" } }
          ]
        }
        """)
        let load = store().load()
        XCTAssertEqual(load.document.view(id: "dup")?.name, "第一条")
        XCTAssertEqual(load.document.views.filter { $0.id == "dup" }.count, 1)
        XCTAssertTrue(load.diagnostics.contains { $0.message.contains("Duplicate view ID") })
    }

    func testUnsupportedVersionIsReadOnlyAndSurvivesEveryWriteEntry() throws {
        let original = """
        { "version": 2, "views": [ { "id": "future", "name": "未来视图", "kind": "search", "source": { "query": "is:pr" } } ] }
        """
        try writeRaw(original)

        let target = store()
        let load = target.load()
        XCTAssertEqual(load.problem, .unsupportedVersion(found: 2))
        XCTAssertTrue(load.isReadOnly)
        XCTAssertEqual(load.document.views.map(\.id), BuiltinViews.orderedIDs, "newer config is not interpreted")

        let view = search(id: "new")
        XCTAssertThrowsError(try target.mutate { $0.version = 1 }) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.upsert(view)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.delete(id: BuiltinViews.authoredID)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.reorder(ids: BuiltinViews.orderedIDs)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.setPinned(id: BuiltinViews.authoredID, true)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.setHidden(id: BuiltinViews.authoredID, true)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.detach(id: view.id)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }
        XCTAssertThrowsError(try target.setBadgePolicy(BadgePolicy(includeViewIds: []))) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly)
        }
        let stalePreview = TeamImportPreview(changes: [], warnings: [], baseRevision: 0, document: SavedViewsDocument())
        XCTAssertThrowsError(try target.commit(stalePreview)) { XCTAssertEqual($0 as? SavedViewsStoreError, .readOnly) }

        let onDisk = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(onDisk, original, "the newer file must be byte-identical after refused writes")
    }

    func testCorruptFileIsBackedUpAndBuiltinsTakeOver() throws {
        let original = "{ this is not json"
        try writeRaw(original)

        let load = store().load()
        guard case .unreadable(let backup) = load.problem else {
            return XCTFail("expected .unreadable, got \(String(describing: load.problem))")
        }
        XCTAssertFalse(load.isReadOnly)
        XCTAssertEqual(load.document.views.map(\.id), BuiltinViews.orderedIDs)
        let backupURL = try XCTUnwrap(backup)
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), original)

        // The bad file is moved aside, so a second launch does not fail on it again.
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // A write then starts a fresh file.
        try store().upsert(search(id: "fresh"))
        let reloaded = store().load()
        XCTAssertNil(reloaded.problem)
        XCTAssertNotNil(reloaded.document.view(id: "fresh"))
    }

    func testPreviewReadsNeverTouchTheFileButLoadingStillRecovers() throws {
        let original = "{ not json"
        try writeRaw(original)

        // A preview/snapshot read must not move the file aside; only the explicit load
        // path is allowed to recover.
        _ = store().snapshot()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)
        XCTAssertThrowsError(try store().previewPackage(Data(#"{"version": 1, "views": []}"#.utf8)))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)

        // The launch path does recover once.
        let load = store().load()
        XCTAssertNotNil(load.problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let backups = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains("invalid-") }
        XCTAssertEqual(backups.count, 1, "one backup, not one per launch")
    }

    func testRecoveryKeepsTheOriginalBytesAndNeverRunsWithoutTheLock() throws {
        let original = "{ broken"
        try writeRaw(original)
        let load = store().load()
        guard case .unreadable(let backup?) = load.problem else {
            return XCTFail("expected a backup, got \(String(describing: load.problem))")
        }
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testRecoveryIsSkippedWhenTheLockCannotBeTaken() throws {
        try writeRaw("{ broken")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        let load = SavedViewsStore(directory: directory).load()
        guard case .unreadable(let backup) = load.problem else {
            return XCTFail("expected .unreadable, got \(String(describing: load.problem))")
        }
        XCTAssertNil(backup, "without the exclusive lock nothing is moved")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "{ broken")
    }

    func testAValidDocumentWrittenBeforeLoadIsNeverMoved() throws {
        let target = store()
        try target.upsert(search(id: "kept"))
        let bytes = try Data(contentsOf: fileURL)

        let load = target.load()
        XCTAssertNil(load.problem)
        XCTAssertNotNil(load.document.view(id: "kept"))
        XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
    }

    func testIntegerTypesAreExactAtTheEdges() throws {
        XCTAssertEqual(JSONType.integer(NSNumber(value: Int.max)), Int.max)
        XCTAssertNil(JSONType.integer(NSNumber(value: 9_223_372_036_854_775_808.0)), "one past Int.max")
        XCTAssertEqual(JSONType.integer(NSNumber(value: Int.min)), Int.min)
        XCTAssertEqual(JSONType.integer(NSNumber(value: 0.0)), 0)
        // The same edges as JSON text: this is where int64Value would have wrapped and
        // where doubleValue would have landed on a representable neighbour.
        let edges = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: Data(#"{"hi": 9223372036854775808, "lo": -9223372036854775809, "max": 9223372036854775807, "min": -9223372036854775808, "precise": 9007199254740993, "one": 1.0, "half": 1.5}"#.utf8)
            ) as? [String: Any]
        )
        XCTAssertNil(JSONType.integer(edges["hi"]), "one past Int.max")
        XCTAssertNil(JSONType.integer(edges["lo"]), "one below Int.min")
        XCTAssertEqual(JSONType.integer(edges["max"]), Int.max)
        XCTAssertEqual(JSONType.integer(edges["min"]), Int.min)
        XCTAssertEqual(JSONType.integer(edges["precise"]), 9_007_199_254_740_993, "2^53+1 keeps its last digit")
        XCTAssertEqual(JSONType.integer(edges["one"]), 1)
        XCTAssertNil(JSONType.integer(edges["half"]))
        XCTAssertEqual(JSONType.integer(NSNumber(value: 1.0)), 1, "an integral float is an integer")
        XCTAssertNil(JSONType.integer(NSNumber(value: 1.5)))
        XCTAssertEqual(JSONType.boolean(NSNumber(value: true)), true)
        XCTAssertNil(JSONType.boolean(NSNumber(value: 1)), "1 is a number, not a boolean")
        XCTAssertNil(JSONType.integer(NSNumber(value: true)), "true is not a number, even as 1")
    }

    func testSnapshotPairsDocumentWithItsOwnRevision() throws {
        let target = store()
        try target.upsert(search(id: "first"))
        let before = target.snapshot()

        try target.upsert(search(id: "second"))
        let after = target.snapshot()

        XCTAssertNotEqual(before.revision, after.revision)
        XCTAssertNil(before.load.document.view(id: "second"))
        XCTAssertNotNil(after.load.document.view(id: "second"))
        XCTAssertEqual(after.revision, target.revision())
    }

    func testUnreadableFileRefusesWritesAndKeepsTheOnlyCopy() throws {
        try writeRaw(#"{"version": 1, "views": []}"#)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path) }

        let target = store()
        let load = target.load()
        guard case .unreadable = load.problem else {
            return XCTFail("expected .unreadable, got \(String(describing: load.problem))")
        }
        XCTAssertThrowsError(try target.upsert(search(id: "new"))) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .fileUnreadable)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), #"{"version": 1, "views": []}"#)
    }

    func testLockFailureIsReportedAsALockProblem() throws {
        let blocker = directory.appendingPathComponent("not-a-directory")
        try Data().write(to: blocker)
        let target = SavedViewsStore(directory: blocker)

        XCTAssertThrowsError(try target.upsert(search(id: "any"))) { error in
            guard case .some(.lockUnavailable(let reason)) = error as? SavedViewsStoreError else {
                return XCTFail("expected .lockUnavailable, got \(error)")
            }
            XCTAssertFalse(reason.isEmpty, "the underlying reason is kept for the log")
        }
    }

    // MARK: - Restart, order, pinning

    func testRestartRestoresOrderPinningAndScope() throws {
        let first = store()
        try first.mutate { document in
            document.views.append(search(id: "second", pinned: true))
            document.views.append(search(id: "third"))
            document.badgePolicy = BadgePolicy(includeViewIds: ["second"], countMode: .blockedOnly)
        }
        // `reorder` must name every view exactly once, so the built-in tail comes from the
        // definition list rather than a hand-written copy that goes stale when a view is added.
        try first.reorder(ids: ["third", "second"] + BuiltinViews.orderedIDs)
        try first.setHidden(id: BuiltinViews.authoredID, true)

        let reloaded = store().load()
        // The stored order wins, including a custom view dragged above a built-in, so
        // the derived shortcuts keep the arrangement the user chose.
        XCTAssertEqual(
            reloaded.document.views.map(\.id),
            ["third", "second"] + BuiltinViews.orderedIDs
        )
        XCTAssertTrue(try XCTUnwrap(reloaded.document.view(id: "second")).display.pinned)
        XCTAssertTrue(try XCTUnwrap(reloaded.document.view(id: BuiltinViews.authoredID)).isHidden)
        XCTAssertEqual(reloaded.document.badgePolicy, BadgePolicy(includeViewIds: ["second"], countMode: .blockedOnly))
        // Shortcuts follow slot position now, not stored order, so the assertion reads the slots: the
        // three pinned views take the three slots in stored order, behind nothing.
        // Authored is hidden above, and the bar never offers a hidden view: its pin flag is kept
        // (so unhiding restores the arrangement) but it takes no slot, which is why only the
        // review-requested built-in stands beside the custom view.
        XCTAssertEqual(
            PinnedSlotsAdapter.slots(from: reloaded.document.views).pinnedViewIDs(),
            ["second", BuiltinViews.reviewRequestedID],
            "the bar holds the pinned, visible views in stored order"
        )
    }

    func testReorderMustNameEveryViewExactlyOnce() {
        let target = store()
        XCTAssertThrowsError(try target.reorder(ids: [BuiltinViews.authoredID])) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .reorderMismatch)
        }
    }

    // MARK: - Built-in compatibility

    func testBuiltinsCannotBeDeletedButCanBeHiddenAndRestored() throws {
        let target = store()
        XCTAssertThrowsError(try target.delete(id: BuiltinViews.authoredID)) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .builtinNotDeletable(BuiltinViews.authoredID))
        }
        try target.setHidden(id: BuiltinViews.authoredID, true)
        XCTAssertTrue(try XCTUnwrap(store().load().document.view(id: BuiltinViews.authoredID)).isHidden)

        // A file that renames or drops a built-in is repaired without losing the user's
        // own choices.
        try writeRaw("""
        {
          "version": 1,
          "views": [
            { "id": "builtin-authored", "name": "我的旧名字", "icon": "star", "kind": "search",
              "source": { "query": "is:pr author:@me" },
              "display": { "pinToMenuBar": true } },
            { "id": "custom", "name": "自定义", "kind": "search", "source": { "query": "is:pr" } }
          ]
        }
        """)
        let load = store().load()
        let ids = load.document.views.map(\.id)
        XCTAssertEqual(Set(ids), Set(BuiltinViews.orderedIDs + ["custom"]),
                       "every built-in exists exactly once alongside the user's own view")
        XCTAssertEqual(ids.last, "custom", "the user's view keeps its position")
        let authored = try XCTUnwrap(load.document.view(id: BuiltinViews.authoredID))
        XCTAssertEqual(authored.name, "Authored")
        XCTAssertEqual(authored.icon, "person.crop.circle")
        XCTAssertEqual(authored.kind, .builtin)
        XCTAssertTrue(authored.display.pinned, "the user's pin survives the repair")
    }

    // MARK: - Draft validation

    func testTwoStoreInstancesShareOneSerializedEntry() throws {
        // The same file through two independently created stores must not lose an update.
        let first = store()
        let second = store()
        try first.upsert(search(id: "from-first"))
        try second.upsert(search(id: "from-second"))

        let ids = store().load().document.views.map(\.id)
        XCTAssertTrue(ids.contains("from-first"))
        XCTAssertTrue(ids.contains("from-second"))
        XCTAssertEqual(Set(ids).count, ids.count, "no duplicated entries")

        // A snapshot pairs the document with the revision of that same read.
        let snapshot = first.snapshot()
        XCTAssertEqual(snapshot.revision, first.revision())
        XCTAssertEqual(snapshot.load.document, first.load().document)
    }

    func testEditingAHiddenPinnedViewPreservesItsVisibility() throws {
        let hidden = SavedViewDefinition(id: "hidden-search", name: "Hidden", kind: .search,
                                         source: SavedViewSource(query: "is:pr is:open"),
                                         display: ViewDisplay(pinned: true), isHidden: true)
        var draft = SavedViewDraft(editing: hidden)
        draft.query = "is:pr is:closed"
        let updated = try XCTUnwrap(SavedViewsDraftValidator.validate(draft, existing: nil).definition)
        XCTAssertTrue(updated.isHidden)
        XCTAssertTrue(updated.display.pinned)
        XCTAssertEqual(updated.source.query, "is:pr is:closed")
    }

    func testDraftValidationReportsStableCodes() {
        let draft = SavedViewDraft(name: "", kind: .search, query: "", refreshPolicy: ViewRefreshPolicy(intervalSeconds: 60, maxItems: 500))
        guard case .invalid(let issues) = SavedViewsDraftValidator.validate(draft, existing: nil) else {
            return XCTFail("expected invalid")
        }
        XCTAssertTrue(issues.contains(.missingName))
        XCTAssertTrue(issues.contains(.missingQuery))
        XCTAssertTrue(issues.contains(.intervalTooShort(60)))
        XCTAssertTrue(issues.contains(.maxItemsOutOfRange(500)))
        XCTAssertEqual(issues.first { $0 == .missingName }?.code, "missing_name")
        XCTAssertFalse(try! XCTUnwrap(issues.first { $0 == .missingName }).message.isEmpty)

        let milestone = SavedViewDraft(name: "发版", kind: .milestone, milestoneRepo: "sampleorg", milestoneIdentifier: "")
        guard case .invalid(let milestoneIssues) = SavedViewsDraftValidator.validate(milestone, existing: nil) else {
            return XCTFail("expected invalid")
        }
        XCTAssertTrue(milestoneIssues.contains(.invalidRepo("sampleorg")))
        XCTAssertTrue(milestoneIssues.contains(.missingMilestoneTitle))
    }

    func testDraftValidationProducesAStoreableDefinitionWithWarnings() throws {
        let draft = SavedViewDraft(name: "待认领 外部 PR", kind: .search, query: "org:SampleOrg is:open")
        guard case .ok(let definition, let warnings) = SavedViewsDraftValidator.validate(draft, existing: nil) else {
            return XCTFail("expected ok")
        }
        XCTAssertNotNil(definition.id.range(of: SavedViewDefinition.idPattern, options: .regularExpression))
        XCTAssertEqual(definition.id, "pr", "only the ASCII part survives in a derived ID")

        // A name with no ASCII characters at all falls back to a hash.
        XCTAssertTrue(SavedViewsDraftValidator.slug(from: "待认领外部").hasPrefix("view-"))
        XCTAssertEqual(definition.kind, .search)
        XCTAssertEqual(definition.scope, .personal)
        XCTAssertEqual(warnings.map(\.code), [.missingIsPR])
        XCTAssertFalse(warnings[0].message.isEmpty)

        // The definition round-trips through the store unchanged.
        let target = store()
        try target.upsert(definition)
        XCTAssertEqual(store().load().document.view(id: definition.id), definition)

        // A second view with the same generated ID is rejected instead of silently
        // overwriting the first.
        guard case .invalid(let issues) = SavedViewsDraftValidator.validate(draft, existing: store().load().document) else {
            return XCTFail("expected duplicate identifier")
        }
        XCTAssertTrue(issues.contains(.identifierTaken(definition.id)))
    }

    // MARK: - Search query two-way editing

    func testParsingAQueryKeepsTheTokensTheFormCannotShow() {
        let conditions = SearchQueryConditions(query: "is:pr is:open assignee:@me label:bug foo:bar baz")

        XCTAssertEqual(conditions.state, .open)
        XCTAssertTrue(conditions.assignedToViewer)
        XCTAssertEqual(conditions.labels, ["bug"])
        XCTAssertEqual(conditions.other, ["is:pr", "foo:bar", "baz"],
            "Everything the form does not model stays, in the order it was written")
    }

    func testRenderingKeepsEveryTokenAndOnlyMovesTheOnesTheFormShows() {
        let original = "is:pr is:open assignee:@me label:bug foo:bar baz"
        let rendered = SearchQueryConditions(query: original).query

        XCTAssertEqual(rendered, "is:open assignee:@me label:bug is:pr foo:bar baz")
        XCTAssertEqual(Set(rendered.split(separator: " ")), Set(original.split(separator: " ")),
            "Opening the editor and saving must not drop or invent a single token")
    }

    func testChangingOneConditionChangesExactlyOneToken() {
        var conditions = SearchQueryConditions(query: "is:open assignee:@me label:bug")
        conditions.state = .closed
        XCTAssertEqual(conditions.query, "is:closed assignee:@me label:bug")

        conditions.reviewRequestedFromViewer = true
        XCTAssertEqual(conditions.query, "is:closed assignee:@me review-requested:@me label:bug")
    }

    func testClearingEveryConditionLeavesOnlyWhatTheFormCannotShow() {
        var conditions = SearchQueryConditions(query: "is:open assignee:@me label:bug is:pr")
        conditions.state = nil
        conditions.assignedToViewer = false
        conditions.labels = []
        XCTAssertEqual(conditions.query, "is:pr")
    }

    /// Documented, not accidental: the form holds one state, so a query with two `is:`
    /// tokens comes back with the last one only.
    func testRepeatedStateTokensCollapseToTheLastOne() {
        XCTAssertEqual(SearchQueryConditions(query: "is:open is:closed").query, "is:closed")
    }

    func testRoundTrippingTwiceIsStable() {
        let once = SearchQueryConditions(query: "is:pr review-requested:@me label:a label:b draft:true").query
        let twice = SearchQueryConditions(query: once).query
        XCTAssertEqual(once, twice)
    }


    // MARK: - Draft preview

    private func previewEvaluation(
        count: Int,
        membershipKnown: Bool = true,
        incompleteSources: [String] = []
    ) -> SavedViewEvaluation {
        let prs = (1...max(count, 1)).prefix(count).map { number in
            SavedViewEvaluationPR(
                repository: "sampleorg/client",
                number: number,
                title: "PR \(number)",
                authorLogin: nil,
                url: URL(string: "https://github.com/sampleorg/client/pull/\(number)")!,
                stageRaw: "open",
                actorRaw: "reviewer",
                blockers: [],
                updatedAt: Date(timeIntervalSince1970: 0),
                mergedAt: nil
            )
        }
        return SavedViewEvaluation(
            id: "preview",
            name: "Preview",
            kind: "search",
            scope: "personal",
            isPinned: false,
            isHidden: false,
            lastSyncedAt: nil,
            prs: Array(prs),
            membershipKnown: membershipKnown,
            progress: nil,
            incompleteSources: incompleteSources
        )
    }

    func testPreviewShowsThreeOfAtMostFiveFetched() {
        XCTAssertEqual(SavedViewDraftPreview.fetchedLimit, 5)
        XCTAssertEqual(SavedViewDraftPreview.shownLimit, 3)

        let preview = SavedViewDraftPreview(evaluation: previewEvaluation(count: 9))
        XCTAssertEqual(preview.fetched, 5, "The preview keeps at most five rows")
        XCTAssertEqual(preview.shown.count, 3, "and shows only the first three of them")
        XCTAssertEqual(preview.shown.map(\.number), [1, 2, 3])
        XCTAssertEqual(preview.total, 9, "The total is the real one, not the fetched count")
        // The positive pairing for the two "incomplete" assertions below: with nothing
        // unreadable and a known membership the preview must claim completeness.
        XCTAssertEqual(preview.gaps, [])
        XCTAssertTrue(preview.isComplete)
    }

    func testAnUnknownMembershipIsNotZeroResults() {
        let preview = SavedViewDraftPreview(evaluation: previewEvaluation(count: 0, membershipKnown: false))

        XCTAssertNil(preview.total, "An unknown total must not become 0")
        XCTAssertEqual(preview.gaps, [.membershipUnknown])
        XCTAssertFalse(preview.isComplete)
        XCTAssertEqual(preview.summary, "0 of 0 fetched, total unknown")
    }

    func testUnreadableSourcesAreCarriedIntoThePreview() {
        let preview = SavedViewDraftPreview(
            evaluation: previewEvaluation(count: 2, incompleteSources: ["authored", "mentions"])
        )

        XCTAssertEqual(preview.gaps, [.sourcesUnreadable(["authored", "mentions"])])
        XCTAssertFalse(preview.isComplete, "Absence proves nothing while a source is unread")
        XCTAssertEqual(preview.total, 2)
    }

    func testPreviewSummaryStatesOnlyWhatItKnows() {
        XCTAssertEqual(SavedViewDraftPreview(evaluation: previewEvaluation(count: 1)).summary,
                       "1 of 1 fetched, 1 match")
        XCTAssertEqual(SavedViewDraftPreview(evaluation: previewEvaluation(count: 9)).summary,
                       "3 of 5 fetched, 9 matches")
    }


    // MARK: - Preview is a read

    /// The durable version of "previewing writes nothing": it watches the store the page is
    /// actually holding, so it holds for any provider, not just the fixture one.
    @MainActor
    func testAskingForAPreviewNeverWritesTheStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SavedViewsStore(directory: directory)
        try store.applyViews([search(id: "kept")], expectedRevision: 0)
        let file = directory.appendingPathComponent(SavedViewsStore.fileName)
        let before = try Data(contentsOf: file)

        let model = SettingsViewsModel(store: store) { definition, _, _ in
            SavedViewEvaluation(
                id: definition.id,
                name: definition.name,
                kind: definition.kind.rawValue,
                scope: definition.scope.rawValue,
                isPinned: false,
                isHidden: false,
                lastSyncedAt: nil,
                prs: [],
                membershipKnown: true,
                progress: nil,
                incompleteSources: []
            )
        }
        model.beginNewView(kind: .search)
        model.editor?.name = "Unsaved"
        model.editor?.query = "is:pr"

        model.requestPreview()

        XCTAssertNotNil(model.preview, "The provider answered")
        XCTAssertEqual(try Data(contentsOf: file), before, "A preview must not write the store")
        // The editor is a copy: a preview must not move its text into the page's draft either.
        XCTAssertFalse(model.hasChanges, "nothing was committed, so the page draft is unchanged")
        XCTAssertEqual(model.editor?.name, "Unsaved", "the editor still holds what was typed")
    }

    // MARK: - Editing a committed view

    @MainActor
    private func editingModel(with definitions: [SavedViewDefinition]) -> SettingsViewsModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("edit-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = SavedViewsStore(directory: directory)
        try? store.applyViews(definitions, expectedRevision: 0)
        let model = SettingsViewsModel(store: store)
        model.reload()
        return model
    }

    /// A committed view is only editable through the editor, so the row's edit action has to
    /// reach a definition the page already holds: query included, and without touching the draft.
    @MainActor
    func testEditingACommittedViewReopensItsDefinitionInTheEditor() {
        let model = editingModel(with: [search(id: "custom-1", name: "Mine")])
        model.beginEdit("custom-1")

        XCTAssertEqual(model.editor?.existingID, "custom-1", "the editor edits the view it was asked for")
        XCTAssertEqual(model.editor?.query, "org:SampleOrg is:pr is:open", "the query comes back with the editor")
        XCTAssertFalse(model.hasChanges, "opening the editor for an unchanged view is not an edit yet")
    }

    /// A refused edit is not an operation, so it may not carry a side effect either.
    ///
    /// This is the contract that separates the current `beginEdit` from the version that
    /// cleared the pending slot before guarding: a view id the page may not edit leaves
    /// everything else as it found it. Worth pinning because both versions pass the assertion
    /// above, so a later refactor could move the line back without anything going red.
    @MainActor
    func testEditingABuiltinViewOpensNothing() {
        let model = editingModel(with: [search(id: "custom-1")])
        model.pendingSlot = 3

        model.beginEdit("builtin-authored")

        XCTAssertNil(model.editor, "a built-in's definition is the app's, not the user's to rewrite")
        XCTAssertEqual(model.pendingSlot, 3, "a refused edit leaves the slot it found alone")
    }

    @MainActor
    func testReplacingALabelTemplateEditorDoesNotRequireALabelOrClaimItsSlot() {
        let model = editingModel(with: [search(id: "custom-1")])
        let originalSlots = model.draftSlots.pinnedViewIDs()
        for kind in [SavedViewKind.search, .milestone] {
            model.beginNewView()
            model.pendingSlot = 3
            model.templateRequestsOneLabel = true

            model.beginNewView(kind: kind)
            model.editor?.name = "Normal \(kind.rawValue)"
            model.editor?.query = "is:pr"
            model.editor?.milestoneRepo = "SampleOrg/sampleorg"
            model.editor?.milestoneIdentifier = "Next"
            model.commitEditing()
            XCTAssertNil(model.editor, "a valid \(kind) needs no template label")
            XCTAssertEqual(model.draftSlots.pinnedViewIDs(), originalSlots)
        }

        model.beginNewView()
        model.pendingSlot = 3
        model.templateRequestsOneLabel = true
        model.beginEdit("custom-1")
        model.editor?.query = "is:pr is:closed"
        model.commitEditing()
        XCTAssertNil(model.editor)
        XCTAssertEqual(model.draft.first { $0.id == "custom-1" }?.source.query, "is:pr is:closed")
        XCTAssertEqual(model.draftSlots.pinnedViewIDs(), originalSlots)
    }

    // MARK: - The pending slot a template drop leaves

    @MainActor
    private func pendingSlotModel() -> SettingsViewsModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = SettingsViewsModel(store: SavedViewsStore(directory: directory))
        model.reload()
        return model
    }

    @MainActor
    func testStartingAnotherEditorForgetsTheSlotAWaitWasHolding() {
        let model = pendingSlotModel()
        model.beginNewView(kind: .search)
        model.pendingSlot = 2

        model.beginNewView(kind: .milestone)
        XCTAssertNil(model.pendingSlot, "a new editor must not inherit the slot a template was waiting for")

        model.pendingSlot = 3
        model.cancelEditing()
        XCTAssertNil(model.pendingSlot, "cancel has to forget it too")
    }

    @MainActor
    func testALabelsTemplateTakesExactlyOneLabel() {
        let model = pendingSlotModel()
        model.beginNewView(kind: .search)
        model.pendingSlot = 1
        model.templateRequestsOneLabel = true
        model.editor?.name = "Needs a label"
        model.editor?.query = "is:open"

        model.commitEditing()
        XCTAssertEqual(model.editorIssues.map(\.code), ["label_template_needs_one_label"], "no label at all is refused")
        XCTAssertNotNil(model.editor, "the editor stays open so the user can fix it")

        model.editor?.query = "is:open label:bug label:docs"
        model.commitEditing()
        XCTAssertEqual(model.editorIssues.map(\.code), ["label_template_needs_one_label"], "two labels is also refused")

        model.editor?.query = "is:open label:bug"
        model.commitEditing()
        XCTAssertTrue(model.editorIssues.isEmpty)
        XCTAssertNil(model.editor)
        XCTAssertNil(model.pendingSlot, "the slot is filled and the wait ends")
        // A fresh store seeds the built-ins with their canonical pin, so the review-requested one is
        // already in the bar; the template's view takes the slot the drop asked for, ahead of it.
        XCTAssertEqual(model.draftSlots.pinnedViewIDs(), ["needs-a-label", BuiltinViews.authoredID, BuiltinViews.reviewRequestedID],
            "with room left, the completed template inserts without replacing the old occupant")
    }


    @MainActor
    func testRejectedDropCannotPromiseAChangeOnHover() {
        let model = pendingSlotModel()
        let before = model.draftSlots
        for (id, fromPool) in [("missing-view", true), ("stale-bar-view", false), (PinnedSlots.allID, true)] {
            XCTAssertEqual(model.dropEffect(id, on: 1, fromPool: fromPool), .none)
            XCTAssertFalse(model.dropView(id, on: 1, fromPool: fromPool))
        }
        XCTAssertEqual(model.draftSlots, before)
    }

    @MainActor
    func testThePageNumbersTheBarTheWayTheBarBindsIt() {
        let model = pendingSlotModel()
        // The fixed whole-list cell takes ⌘1, so a view in the first right slot is ⌘2 — the page
        // used to count pinned views from 1 and advertise a shortcut that opens the whole list.
        // A fresh store seeds the built-in default: My PRs and Reviews occupy the three right slots
        // in that order, so they are ⌘2 and ⌘3 — never ⌘1, which opens the whole list.
        XCTAssertEqual(model.shortcuts, [BuiltinViews.authoredID: 2, BuiltinViews.reviewRequestedID: 3])

        model.beginNewView(kind: .search)
        model.editor?.name = "Slot two"
        model.editor?.query = "is:open"
        model.commitEditing()
        let created = try! XCTUnwrap(model.draft.last?.id)
        model.pinView(created, at: 1)

        XCTAssertEqual(model.shortcuts[created], 2, "the first right slot is ⌘2, because ⌘1 is the whole list")
        for number in model.shortcuts.values {
            XCTAssertTrue((1...PinnedSlots.slotCount).contains(number), "beyond slot 4 nothing is bound")
        }
    }

    @MainActor
    func testDroppingAViewOutsideTheBarTakesItOff() {
        let model = pendingSlotModel()
        model.beginNewView(kind: .search)
        model.editor?.name = "Dragged out"
        model.editor?.query = "is:open"
        model.commitEditing()
        let created = try! XCTUnwrap(model.draft.last?.id)
        model.pinView(created, at: 1)
        XCTAssertEqual(model.draftSlots.slot(of: created), 1)

        // The drop area only knows the dragged view's id, so that is what the page translates.
        let slot = try! XCTUnwrap(model.draftSlots.slot(of: created))
        model.unpinSlot(at: slot)

        XCTAssertNil(model.draftSlots.slot(of: created), "a view dragged out of the bar is no longer pinned")
        XCTAssertEqual(model.draftSlots.pinnedViewIDs(), [BuiltinViews.reviewRequestedID],
            "the built-in default keeps its place; only the dragged view left")
    }


    // MARK: - Pool reorder and leaving a dirty draft

    @MainActor
    func testARowDroppedOnAnotherRowLandsInFrontOfIt() {
        let model = pendingSlotModel()
        for name in ["first", "second", "third"] {
            model.beginNewView(kind: .search)
            model.editor?.name = name
            model.editor?.query = "is:open"
            model.commitEditing()
        }
        let ids = model.draft.map(\.id)
        XCTAssertEqual(ids.count >= 3, true)
        let last = try! XCTUnwrap(ids.last)
        let target = try! XCTUnwrap(ids.count > 1 ? ids[1] : nil)

        model.move(last, before: target)
        var after = model.draft.map(\.id)
        XCTAssertEqual(after.firstIndex(of: last), after.firstIndex(of: target).map { $0 - 1 },
            "the dragged row sits directly in front of the row it was dropped on")

        // Dragging downwards is the mirror case: the row must not land one too far.
        let head = try! XCTUnwrap(after.first)
        let tail = try! XCTUnwrap(after.last)
        model.move(head, before: tail)
        after = model.draft.map(\.id)
        XCTAssertEqual(after.last, tail)
        XCTAssertEqual(after.dropLast().last, head, "dropping onto a later row puts the dragged row just before it")

        // Dropping a row on itself is a no-op rather than a shuffle.
        let before = model.draft.map(\.id)
        model.move(head, before: head)
        XCTAssertEqual(model.draft.map(\.id), before)
    }

    @MainActor
    func testTheWindowAsksBeforeThrowingAwayADirtyDraft() {
        let guardState = SettingsViewsLeaveGuard()
        XCTAssertFalse(guardState.requestLeave(to: .tab(.views)), "a clean draft leaves without a question")

        var dirty = true
        guardState.isDirty = { dirty }
        XCTAssertTrue(guardState.requestLeave(to: .tab(.general)))
        XCTAssertEqual(guardState.pendingDestination, .tab(.general))

        XCTAssertNil(guardState.answer(.cancel), "cancelling the question keeps the user where they were")
        XCTAssertNil(guardState.pendingDestination, "and leaves no question behind for the next edit")

        guardState.requestLeave(to: .close)
        XCTAssertEqual(guardState.answer(.discard), .close, "discarding still goes where the user wanted")

        dirty = false
        XCTAssertFalse(guardState.hasUnsavedChanges)
        XCTAssertFalse(guardState.requestLeave(to: .close), "a clean draft leaves without a question")
    }

    @MainActor
    func testDiscardingLeavesNothingBehindForTheNextVisit() {
        let model = pendingSlotModel()
        model.beginNewView(kind: .search)
        model.pendingSlot = 2
        model.templateRequestsOneLabel = true
        model.editor?.name = "Abandoned"
        model.editor?.query = "is:open label:bug"
        XCTAssertTrue(model.hasUnsavedWork)

        model.discardEverything()

        XCTAssertNil(model.editor, "the edit the user said no to is gone")
        XCTAssertNil(model.pendingSlot, "and so is the slot it was waiting for")
        XCTAssertFalse(model.templateRequestsOneLabel)
        XCTAssertTrue(model.editorIssues.isEmpty)
        XCTAssertFalse(model.hasUnsavedWork, "a reopened page has nothing to warn about")
        XCTAssertEqual(model.draft, model.saved)
    }

    @MainActor
    func testReloadDiscardsTheEditorBeforeAdoptingNewerSavedViews() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SavedViewsStore(directory: directory)
        let model = SettingsViewsModel(store: store)
        model.beginNewView()
        model.editor?.name = "Original"
        model.editor?.query = "is:open"
        XCTAssertTrue(model.saveNow())
        let id = try XCTUnwrap(model.saved.first { !$0.isBuiltin }?.id)

        model.beginEdit(id)
        model.editor?.name = "Unsaved edit"
        model.pendingSlot = 2
        model.templateRequestsOneLabel = true

        let otherModel = SettingsViewsModel(store: store)
        otherModel.rename(id, to: "Saved elsewhere")
        XCTAssertTrue(otherModel.saveNow())
        model.reload()

        XCTAssertFalse(model.hasUnsavedWork)
        XCTAssertNil(model.editor)
        XCTAssertNil(model.pendingSlot)
        XCTAssertFalse(model.templateRequestsOneLabel)
        XCTAssertTrue(model.editorIssues.isEmpty)
        XCTAssertTrue(model.saveNow())
        XCTAssertEqual(SettingsViewsModel(store: store).saved.first { $0.id == id }?.name, "Saved elsewhere")
    }

    @MainActor
    func testSavingListChangesKeepsAnOpenEditor() {
        let model = pendingSlotModel()
        model.beginNewView()
        model.editor?.name = "Still editing"
        model.togglePin(BuiltinViews.authoredID)
        XCTAssertTrue(model.hasChanges)

        model.save()

        XCTAssertFalse(model.hasChanges)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.editor?.name, "Still editing")
    }

    // MARK: - A quoted value stays whole when an unrelated control changes

    func testChangingAnUnrelatedConditionKeepsAQuotedLabelWhole() {
        // The form splits a query on whitespace, so a quoted value used to be cut in two and
        // the second half was then written back next to the wrong qualifier.
        var conditions = SearchQueryConditions(query: "is:pr label:\"help wanted\" label:bug")
        XCTAssertEqual(conditions.labels, ["\"help wanted\"", "bug"])

        conditions.state = .open

        XCTAssertTrue(conditions.query.contains("label:\"help wanted\""),
                      "the quoted label keeps its qualifier and its space: \(conditions.query)")
        XCTAssertTrue(conditions.query.contains("label:bug"))
        XCTAssertFalse(conditions.query.contains("help label"),
                       "no fragment may drift to another qualifier: \(conditions.query)")
    }

    func testReopeningAQuotedQueryAndSavingItChangesNothing() {
        // Idempotence, not string equality: the form normalizes token order by design, so the
        // value that matters is what a second read of the written query produces.
        let once = SearchQueryConditions(query: "is:pr label:\"help wanted\" label:bug")
        XCTAssertEqual(SearchQueryConditions(query: once.query), once)
    }

    func testAQuotedValueIsOneTokenAndUnquotedSpacesStillSeparate() {
        XCTAssertEqual(SearchQueryConditions.tokens(in: "label:\"help wanted\" is:pr"),
                       ["label:\"help wanted\"", "is:pr"])
        XCTAssertEqual(SearchQueryConditions.tokens(in: "label:bug   is:pr "),
                       ["label:bug", "is:pr"])
        // An escaped quote does not end the value early.
        XCTAssertEqual(SearchQueryConditions.tokens(in: "label:\"a\\\"b\""),
                       ["label:\"a\\\"b\""])
    }

    // MARK: - A new view reserves its ID in the draft, not only in the saved file

    func testAViewAddedButNotSavedReservesItsIDForTheNextOne() {
        let first = SavedViewDraft(name: "Team/Repo", kind: .search, query: "is:pr")
        guard case .ok(let definition, _) = SavedViewsDraftValidator.validate(first, existing: nil) else {
            return XCTFail("the first view is valid")
        }
        // Two names that normalize to one slug must collide, not overwrite each other.
        let second = SavedViewDraft(name: "Team Repo", kind: .search, query: "is:pr label:bug")
        XCTAssertEqual(SavedViewsDraftValidator.slug(from: "Team Repo"), definition.id)

        // The saved document is empty on both calls, so only the draft's IDs can refuse it.
        guard case .ok = SavedViewsDraftValidator.validate(second, existing: nil) else {
            return XCTFail("with no draft IDs the second view looks new")
        }
        guard case .invalid(let issues) = SavedViewsDraftValidator.validate(second, existing: nil, takenIDs: [definition.id]) else {
            return XCTFail("expected a duplicate identifier")
        }
        XCTAssertEqual(issues, [.identifierTaken(definition.id)])
    }

    @MainActor
    func testAddingTwoViewsWithTheSameSlugKeepsTheFirst() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-ids-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let model = SettingsViewsModel(store: SavedViewsStore(directory: directory))
        model.reload()

        model.beginNewView(kind: .search)
        model.editor?.name = "Team/Repo"
        model.editor?.query = "is:pr"
        model.commitEditing()
        XCTAssertEqual(model.draft.filter { !$0.isBuiltin }.map(\.id), ["team-repo"])

        model.beginNewView(kind: .search)
        model.editor?.name = "Team Repo"
        model.editor?.query = "is:pr label:bug"
        model.commitEditing()

        XCTAssertEqual(model.editorIssues.map(\.code), ["identifier_taken"],
                       "the second view is refused instead of replacing the first")
        XCTAssertNotNil(model.editor, "the editor stays open on the refusal")
        XCTAssertEqual(model.draft.first { $0.id == "team-repo" }?.source.query, "is:pr",
                       "the first view kept its own query")
    }


}

// MARK: - Menu bar slots

final class PinnedSlotsTests: XCTestCase {
    private let all = "builtin-all"

    private func slots(_ pinning: [String], known: Set<String> = ["a", "b", "c", "d"]) -> PinnedSlots {
        PinnedSlots(pinning: pinning, fixed: all, resolving: known.contains)
    }

    func testTheFirstSlotAlwaysHoldsTheFixedView() {
        for pinning in [[], ["a"], ["a", "b", "c"], [all, "a"]] {
            XCTAssertEqual(slots(pinning).occupants.first, .fixed(all),
                           "every configuration keeps \(all) in the first slot")
        }
    }

    func testAtMostThreeViewsArePinned() {
        XCTAssertEqual(slots(["a", "b", "c", "d"]).pinnedViewIDs(), ["a", "b", "c"],
                       "an older configuration that pinned four keeps the first three in the bar")
    }

    func testRepeatsAndTheFixedViewAreNotPinned() {
        XCTAssertEqual(slots(["a", "a", all, "b"]).pinnedViewIDs(), ["a", "b"],
                       "a repeated view occupies one slot, and the fixed view cannot be pinned again")
    }

    func testAnUnresolvableViewIsNotAnEmptySlot() {
        let pinned = slots(["a", "gone"], known: ["a"])
        XCTAssertEqual(pinned.occupants[2], .unknown("gone"),
                       "a pinned view this build cannot resolve must stay visible as unknown")
        XCTAssertNotEqual(pinned.occupants[2], .empty,
                          "an unknown view is not an empty slot: a drag must not overwrite it unseen")
    }

    func testEmptySlotsPadToFour() {
        XCTAssertEqual(slots(["a"]).occupants, [.fixed(all), .view("a"), .empty, .empty],
                       "the bar always has four slots")
    }

    func testPinningReplacesTheTargetSlot() {
        let pinned = slots(["a", "b"]).pin("c", at: 1)
        XCTAssertEqual(pinned.pinnedViewIDs(), ["c", "b"], "a full bar replaces the slot it is dropped on")
        XCTAssertEqual(pinned.slot(of: "a"), nil, "the replaced view leaves the bar, it is not duplicated")
    }

    func testPinningAMoveDoesNotDuplicate() {
        let pinned = slots(["a", "b", "c"]).pin("c", at: 1)
        XCTAssertEqual(pinned.pinnedViewIDs(), ["c", "b"], "a pinned view moves instead of appearing twice")
    }

    func testTheFixedSlotCannotBePinnedOverOrUnpinned() {
        XCTAssertEqual(slots(["a"]).pin("b", at: 0).occupants[0], .fixed(all),
                       "the first slot belongs to the fixed view")
        XCTAssertEqual(slots(["a"]).unpin(at: 0).occupants[0], .fixed(all),
                       "the fixed view cannot be unpinned")
    }

    func testMovingSwapsTwoSlots() {
        XCTAssertEqual(slots(["a", "b", "c"]).move(from: 1, to: 3).pinnedViewIDs(), ["c", "b", "a"],
                       "slots swap, and an empty slot is a legitimate target")
        XCTAssertEqual(slots(["a", "b"]).move(from: 0, to: 2).pinnedViewIDs(), ["a", "b"],
                       "the fixed slot is not movable")
    }

    func testADragPastTheLastSlotMovesTheViewToTheEnd() {
        // Two views and a drag from slot 1 to slot 3: the bar packs, so the view lands last rather
        // than leaving a hole that would disappear the next time the configuration is saved.
        XCTAssertEqual(slots(["a", "b"]).move(from: 1, to: 3).pinnedViewIDs(), ["b", "a"],
                       "dragging past the last occupied slot puts the view at the end")
    }

    func testTheBarNeverHasAHoleInTheMiddle() {
        let afterUnpin = slots(["a", "b", "c"]).unpin(at: 1)
        XCTAssertEqual(afterUnpin.occupants, [.fixed(all), .view("b"), .view("c"), .empty],
                       "unpinning a slot removes that view and the rest move up, leaving no gap")
        let afterMove = slots(["a", "b", "c"]).move(from: 1, to: 3)
        XCTAssertEqual(afterMove.occupants, [.fixed(all), .view("c"), .view("b"), .view("a")],
                       "and a move leaves the occupied slots contiguous")
    }

    func testTransformsLeaveTheirInputAlone() {
        let original = slots(["a", "b"])
        _ = original.pin("c", at: 1)
        _ = original.unpin(at: 2)
        _ = original.move(from: 1, to: 3)
        XCTAssertEqual(original.pinnedViewIDs(), ["a", "b"],
                       "every transform returns a new value, so a cancelled drag cannot have changed anything")
    }

    func testShortcutsFollowSlotPositions() {
        // Slots 1 and 3 trade places, so the view that was first becomes third: the shortcut belongs
        // to the slot, not to the view, and a drag therefore moves the shortcut with the cell.
        let reordered = slots(["a", "b", "c"]).move(from: 1, to: 3)
        XCTAssertEqual(reordered.slot(of: "a"), 3, "the view dragged to slot 3 answers to the third shortcut")
        XCTAssertEqual(reordered.slot(of: "c"), 1, "and the view left behind keeps the slot it was in")
    }
}

// MARK: - Slot readings

final class SlotReadingTests: XCTestCase {
    private func row(_ number: Int, repository: String = "example/project") -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: "PR \(number)",
            authorLogin: "octocat",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: "inReview",
            actorRaw: "reviewer",
            blockers: [],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            mergedAt: nil
        )
    }

    func testAnUnansweredRoundHasNoNumberRatherThanZero() {
        let reading = SlotReading.read(rows: [row(1), row(2)], coverage: .incomplete, isCounted: { _ in true })
        XCTAssertNil(reading.count, "a round that did not answer must not report 0")
        XCTAssertEqual(reading.coverage, .incomplete)
        XCTAssertTrue(reading.countedIdentities.isEmpty, "and it carries no set that a caller could count instead")
    }

    func testAnAnsweredRoundWithNoMatchesIsAKnownZero() {
        let reading = SlotReading.read(rows: [row(1)], coverage: .known, isCounted: { _ in false })
        XCTAssertEqual(reading.count, 0, "known and empty is 0, which is a fact")
        XCTAssertEqual(reading.coverage, .known)
    }

    func testTheNumberAndItsSetDescribeTheSameRows() {
        let reading = SlotReading.read(rows: [row(1), row(2), row(3)], coverage: .known,
                                       isCounted: { $0.number != 2 })
        XCTAssertEqual(reading.count, 2)
        XCTAssertEqual(reading.countedIdentities, [PullRequestIdentity(repository: "example/project", number: 1),
                                            PullRequestIdentity(repository: "example/project", number: 3)],
                       "the set behind the number is the same two rows, not a second opinion")
    }

    func testRepositorySpellingDoesNotDoubleCount() {
        let reading = SlotReading.read(rows: [row(7, repository: "Owner/Repo"), row(7, repository: "owner/repo")],
                                       coverage: .known, isCounted: { _ in true })
        XCTAssertEqual(reading.count, 1, "one repository spelled two ways is one pull request")
        XCTAssertEqual(reading.countedIdentities.count, 1)
    }

    func testTheSameNumberInAnotherRepositoryIsAnotherRow() {
        let reading = SlotReading.read(rows: [row(7, repository: "a/b"), row(7, repository: "c/d")],
                                       coverage: .known, isCounted: { _ in true })
        XCTAssertEqual(reading.count, 2, "identity is repository and number together")
        XCTAssertEqual(reading.countedIdentities.count, 2)
    }

    func testASubFilterCanKeepFewerRowsThanTheNumberCounts() {
        // The ready slot counts every ready pull request and filters only those idle past the window,
        // so its two answers are allowed to differ. Nothing here forces them to agree.
        let reading = SlotReading.read(rows: [row(1), row(2), row(3)], coverage: .known,
                                       isCounted: { _ in true }, isHighlighted: { $0.number == 3 })
        XCTAssertEqual(reading.count, 3, "the number counts all of them")
        XCTAssertEqual(reading.countedIdentities.count, 3)
        XCTAssertEqual(reading.filterIdentities.count, 1, "and the filter is a different, smaller set")
        XCTAssertEqual(reading.filterIdentities, [PullRequestIdentity(repository: "example/project", number: 3)],
                       "the click keeps only the stale one")
        XCTAssertTrue(reading.hasSubFilter)
    }

    func testATotalSlotHasNoSubFilter() {
        let reading = SlotReading.total(of: [row(1), row(2)])
        XCTAssertEqual(reading.count, 2)
        XCTAssertFalse(reading.hasSubFilter, "the total slot's number is not clickable")
        XCTAssertTrue(reading.filterIdentities.isEmpty, "a total filters nothing")
        XCTAssertEqual(reading.countedIdentities.count, 2, "but it still counts both pull requests")
    }
}

// MARK: - Slots and the stored list

final class PinnedSlotsAdapterTests: XCTestCase {
    private func view(_ id: String, pinned: Bool = false, hidden: Bool = false) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id,
            name: id,
            kind: .search,
            source: SavedViewSource(query: "is:pr"),
            display: ViewDisplay(pinned: pinned),
            isHidden: hidden
        )
    }

    func testTheBarIsDerivedFromTheListAndNothingElse() {
        let bar = PinnedSlotsAdapter.slots(from: [view("a", pinned: true), view("b"), view("c", pinned: true)])
        XCTAssertEqual(bar.pinnedViewIDs(), ["a", "c"], "pinned views come from the list, in list order")
        XCTAssertEqual(bar.occupants[0], .fixed(PinnedSlots.allID), "and the first slot is still the total")
    }

    func testAHiddenViewStaysOutOfTheBarButKeepsItsFlag() {
        let views = [view("a", pinned: true, hidden: true), view("b", pinned: true)]
        XCTAssertEqual(PinnedSlotsAdapter.slots(from: views).pinnedViewIDs(), ["b"],
                       "a hidden view is not offered in the bar")
        XCTAssertTrue(views[0].display.pinned, "but hiding it does not unpin it")
    }

    func testWritingBackMovesPinnedViewsToTheFrontInSlotOrder() {
        let bar = PinnedSlotsAdapter.slots(from: [view("a"), view("b", pinned: true), view("c", pinned: true)])
            .move(from: 1, to: 2)
        let stored = PinnedSlotsAdapter.applying(bar, to: [view("a"), view("b", pinned: true), view("c", pinned: true)])
        XCTAssertEqual(stored.map(\.id), ["c", "b", "a"], "the bar's order is the list's order for pinned views")
        XCTAssertEqual(stored.map(\.display.pinned), [true, true, false])
    }

    func testWritingBackIsIdempotent() {
        let views = [view("a"), view("b", pinned: true), view("c", pinned: true)]
        let once = PinnedSlotsAdapter.applying(PinnedSlotsAdapter.slots(from: views), to: views)
        let twice = PinnedSlotsAdapter.applying(PinnedSlotsAdapter.slots(from: once), to: once)
        XCTAssertEqual(once, twice, "applying what the bar already says changes nothing")
    }

    func testAViewTheBarNamesButTheListLacksIsNotWrittenBack() {
        let bar = PinnedSlots(pinning: ["a", "gone"], fixed: PinnedSlots.allID, resolving: { $0 == "a" })
        XCTAssertEqual(bar.occupants[2], .unknown("gone"))
        let stored = PinnedSlotsAdapter.applying(bar, to: [view("a"), view("b")])
        XCTAssertEqual(stored.map(\.id), ["a", "b"], "the list keeps its views; the bar reports the gap as unknown")
    }

    func testExplicitlyUnpinningSurvivesARoundTrip() {
        let views = [view("a", pinned: true), view("b", pinned: true)]
        let bar = PinnedSlotsAdapter.slots(from: views).unpin(at: 1)
        let stored = PinnedSlotsAdapter.applying(bar, to: views)
        XCTAssertEqual(stored.first { $0.id == "a" }?.display.pinned, false,
                       "a view the user took out of the bar stays out")
        XCTAssertEqual(stored.first { $0.id == "b" }?.display.pinned, true,
                       "and the one still in the bar keeps its pin")
    }
}

// MARK: - First-insertion pin defaults

final class BuiltinPinDefaultTests: XCTestCase {
    func testBuiltinsArrivePinnedForTheBar() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("builtin-pin-\(UUID().uuidString)", isDirectory: true)
        let load = SavedViewsStore(directory: directory).load()
        let pinned = load.document.views.filter { $0.display.pinned }.map(\.id)
        XCTAssertEqual(pinned, [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID],
                       "the two views the bar starts with are pinned when the definitions are inserted")
    }

    func testAStoredUnpinIsNotOverwrittenByTheDefault() {
        var views = BuiltinViews.definitions
        let index = try! XCTUnwrap(views.firstIndex { $0.id == BuiltinViews.authoredID })
        views[index].display.pinned = false
        let normalized = BuiltinViews.normalized(views)
        XCTAssertEqual(normalized.first { $0.id == BuiltinViews.authoredID }?.display.pinned, false,
                       "the canonical default applies on insertion, never to a pin the user changed")
    }

    func testRepairStillCopiesTheFieldsTheAppOwns() {
        var views = BuiltinViews.definitions
        let index = try! XCTUnwrap(views.firstIndex { $0.id == BuiltinViews.mentionsID })
        views[index].name = "Renamed"
        let normalized = BuiltinViews.normalized(views)
        XCTAssertEqual(normalized.first { $0.id == BuiltinViews.mentionsID }?.name, "Mentions",
                       "the app owns the builtin's name, so a stale one is repaired")
    }

    // MARK: - The bar survives a save

    @MainActor
    func testPinnedOrderSurvivesSaveAndReload() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("slots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = SavedViewsStore(directory: directory)
        // Seeded as legal custom views, and written against the revision the store reports:
        // a hard-coded 0 would pass only as long as the store's first revision happens to be 0.
        let seeded = ["first", "second", "third"].map { id in
            SavedViewDefinition(
                id: id, name: id, kind: .search,
                source: SavedViewSource(query: "is:open")
            )
        }
        // The canonical built-ins are seeded as explicitly unpinned. Otherwise normalization would
        // insert them with their default pin, and the assertions below would be reading a bar that
        // contains views this test never placed.
        var unpinned = BuiltinViews.definitions
        for index in unpinned.indices {
            unpinned[index].display.pinned = false
        }
        try store.applyViews(unpinned + seeded, expectedRevision: store.snapshot().revision)

        let model = SettingsViewsModel(store: store)
        model.reload()
        model.pinView("second", at: 1)
        model.pinView("third", at: 2)
        model.save()
        XCTAssertNil(model.errorMessage)

        // A fresh model reads the file, not the state the first one held in memory.
        let reopened = SettingsViewsModel(store: store)
        reopened.reload()
        XCTAssertEqual(reopened.draftSlots.pinnedViewIDs(), ["second", "third"],
            "Saving has to keep the bar order, not only the pinned flags")
        XCTAssertEqual(reopened.draft.filter { $0.display.pinned }.map(\.id), ["second", "third"])
    }
}

// MARK: - Builtin rules

final class BuiltinRuleTests: XCTestCase {
    private func rules(_ id: String) throws -> ViewBlockerRules {
        try XCTUnwrap(BuiltinViews.definitions.first { $0.id == id }?.blockerRules)
    }

    func testAuthoredStalenessAndDrafts() throws {
        let authored = try rules(BuiltinViews.authoredID)
        XCTAssertEqual(authored.staleHours, 48)
        XCTAssertEqual(authored.unassignedReviewHours, 24)
        XCTAssertEqual(authored.treatDraftAsBlocked, false, "a draft of your own is not a blocker")
        XCTAssertEqual(authored.treatOptionalCIFailureAsBlocked, false)
    }

    func testReviewRequestedIsStricterAndSkipsWeekends() throws {
        let reviews = try rules(BuiltinViews.reviewRequestedID)
        XCTAssertEqual(reviews.staleHours, 24)
        XCTAssertEqual(reviews.unassignedReviewHours, 12)
        XCTAssertEqual(reviews.excludeWeekendsForStaleness, true)
        XCTAssertEqual(reviews.ignoreBotOnlyThreads, true)
    }

    func testMentionsIgnoresBotsAndWeekends() throws {
        let mentions = try rules(BuiltinViews.mentionsID)
        XCTAssertEqual(mentions.staleHours, 48)
        XCTAssertEqual(mentions.ignoreBotOnlyThreads, true)
        XCTAssertEqual(mentions.excludeWeekendsForStaleness, true)
    }

    func testBlockedTreatsOptionalCIFailureAsAdvice() throws {
        let blocked = try rules(BuiltinViews.blockedID)
        XCTAssertEqual(blocked.staleHours, 24)
        XCTAssertEqual(blocked.unassignedReviewHours, 12)
        XCTAssertEqual(blocked.treatOptionalCIFailureAsBlocked, false,
                       "an optional check failing is advice, not a hard blocker")
        XCTAssertEqual(blocked.ignoreBotOnlyThreads, true)
    }

    func testReadyNeedsAReviewByDefault() throws {
        let ready = try rules(BuiltinViews.readyID)
        XCTAssertEqual(ready.allowReadyWithoutReview, false)
        XCTAssertEqual(ready.staleHours, 24)
        XCTAssertEqual(ready.excludeWeekendsForStaleness, true)
    }

    func testCIFailingIgnoresDraftsAndOptionalChecks() throws {
        let ci = try rules(BuiltinViews.ciFailingID)
        XCTAssertEqual(ci.staleHours, 24)
        XCTAssertEqual(ci.treatDraftAsBlocked, false)
        XCTAssertEqual(ci.treatOptionalCIFailureAsBlocked, false)
    }

    func testUnassignedCountsHoursWithoutAReviewer() throws {
        let unassigned = try rules(BuiltinViews.unassignedID)
        XCTAssertEqual(unassigned.unassignedReviewHours, 12)
        XCTAssertEqual(unassigned.staleHours, 24)
        XCTAssertEqual(unassigned.treatDraftAsBlocked, false)
        XCTAssertEqual(unassigned.excludeWeekendsForStaleness, true)
    }

    func testDraftsWaitLonger() throws {
        let drafts = try rules(BuiltinViews.draftsID)
        XCTAssertEqual(drafts.staleHours, 72, "your own draft is allowed to sit for three days")
        XCTAssertEqual(drafts.treatDraftAsBlocked, false)
        XCTAssertEqual(drafts.excludeWeekendsForStaleness, true)
    }

    func testAnUnconfiguredRuleStaysUnconfigured() throws {
        let ready = try rules(BuiltinViews.readyID)
        XCTAssertNil(ready.ignoreBotOnlyThreads, "a rule this preset does not set must stay nil, not become a default")
        XCTAssertNil(ready.unassignedReviewHours)
    }

    func testTheBarReadsTheTwoViewsMinim4Named() {
        let bar = PinnedSlotsAdapter.slots(from: BuiltinViews.definitions)
        XCTAssertEqual(bar.pinnedViewIDs(), [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID],
                       "My PRs and Reviews are the views the bar starts with")
    }
}

// MARK: - Membership

final class ViewMembershipTests: XCTestCase {
    private let facts = MembershipFacts(
        viewerLogins: ["CoreBadger", "jiahao.wang@example.com"],
        authorLogin: "corebadger",
        requestedReviewers: ["someone-else"],
        mentionedLogins: ["CoreBadger"],
        labels: ["bug", "Needs-Review"],
        milestoneTitle: "v2.3",
        assignees: ["someone-else"],
        isDraft: true
    )

    func testLoginsCompareCaseInsensitively() {
        XCTAssertEqual(facts.authoredByViewer(), .member, "GitHub logins are case-insensitive")
        XCTAssertEqual(facts.mentionsViewer(), .member)
    }

    func testAReviewRequestedFromSomeoneElseIsNotMembership() {
        XCTAssertEqual(facts.reviewRequestedFromViewer(), .notMember)
    }

    func testLabelsAreMatchedWithoutCase() {
        XCTAssertEqual(facts.carries(labels: ["needs-review"]), .member)
        XCTAssertEqual(facts.carries(labels: ["needs-review", "bug"]), .member)
        XCTAssertEqual(facts.carries(labels: ["bug", "regression"]), .notMember)
    }

    func testMilestoneComparesWithoutCase() {
        XCTAssertEqual(facts.isInMilestone("V2.3"), .member)
        XCTAssertEqual(facts.isInMilestone("v2.4"), .notMember)
    }

    func testDraftStateIsATwoWayAnswer() {
        XCTAssertEqual(facts.draftState(matching: true), .member)
        XCTAssertEqual(facts.draftState(matching: false), .notMember)
    }

    func testAMissingFactIsUnknownNotAnExclusion() {
        let thin = MembershipFacts(authorLogin: "corebadger")
        XCTAssertEqual(thin.authoredByViewer(), .unknown, "without the viewer's identity nobody can say")
        XCTAssertEqual(thin.reviewRequestedFromViewer(), .unknown)
        XCTAssertEqual(thin.carries(labels: ["bug"]), .unknown)
        XCTAssertEqual(thin.isInMilestone("v2.3"), .unknown)
        XCTAssertEqual(thin.draftState(matching: false), .unknown)
    }

    func testNoLabelsCollectedIsUnknownRatherThanEmpty() {
        var noLabels = facts
        noLabels.labels = nil
        XCTAssertEqual(noLabels.carries(labels: ["bug"]), .unknown)
        noLabels.labels = []
        XCTAssertEqual(noLabels.carries(labels: ["bug"]), .notMember,
                       "an answered empty set is a real exclusion and must not read as unknown")
    }

    func testOneCertainExclusionBeatsAnUnknown() {
        XCTAssertEqual(ViewMembership.all([.member, .notMember, .unknown]), .notMember)
    }

    func testOneMissingFactMakesTheCombinedAnswerUnknown() {
        XCTAssertEqual(ViewMembership.all([.member, .unknown]), .unknown)
    }

    func testAllMembersIsMember() {
        XCTAssertEqual(ViewMembership.all([.member, .member]), .member)
        XCTAssertEqual(ViewMembership.all([]), .member, "no conditions means every pull request is in")
    }

    func testAnUnaskedConditionIsNotACondition() {
        XCTAssertEqual(facts.isInMilestone(nil), .unknown)
        XCTAssertEqual(facts.draftState(matching: nil), .unknown)
        XCTAssertEqual(facts.carries(labels: []), .unknown)
    }
}

// MARK: - Slot readings

final class SlotReadingsTests: XCTestCase {
    private func pr(
        _ number: Int,
        category: PRCategory = .mentioned,
        unreadThread: Bool = false,
        needsReview: Bool = false,
        state: PRState = .open,
        hasBaseConflicts: Bool = false,
        conversationComments: [IssueCommentSummary] = [],
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> PullRequest {
        let threads: [ReviewThread] = unreadThread
            ? [ReviewThread(id: "t\(number)", isResolved: false, isOutdated: false, path: "a.swift",
                            line: 1,
                            comments: [ReviewComment(id: "c\(number)", author: "x", body: "hi",
                                                     createdAt: updatedAt)])]
            : []
        return PullRequest(
            id: number, number: number, title: "PR \(number)", author: "tester", authorAvatarURL: nil,
            repositoryOwner: "owner", repositoryName: "repo",
            url: URL(string: "https://github.com/owner/repo/pull/\(number)")!,
            state: state, isDraft: false,
            createdAt: updatedAt.addingTimeInterval(-3600), updatedAt: updatedAt, mergedAt: nil,
            body: nil, conversationComments: conversationComments, lastCommitAt: updatedAt, headCommitOid: "abc",
            reviewThreads: threads, category: category, hasBaseConflicts: hasBaseConflicts,
            ciStatus: .success, checkSuccessCount: 1, checkFailureCount: 0, checkPendingCount: 0,
            githubCIState: "SUCCESS", myLastReviewState: nil, myLastReviewAt: nil,
            reviewAttention: needsReview ? .needed : .excluded,
            reviewRequestedAt: needsReview ? updatedAt : nil,
            myThreadsAllResolved: false, approvalCount: 0, changesRequestedCount: 0,
            ciExtendedInfo: nil
        )
    }

    private var bar: PinnedSlots {
        PinnedSlots(pinning: [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID],
                    fixed: PinnedSlots.allID, resolving: { _ in true })
    }

    func testAllCountsTheWholeOpenSetNotAUnionOfViews() {
        let readings = SlotReadings.readings(
            slots: bar,
            pullRequests: [pr(1), pr(2, category: .authored), pr(3)],
            openSetComplete: true
        )
        XCTAssertEqual(readings[PinnedSlots.allID]?.count, 3,
                       "every open pull request, whatever view it belongs to")
    }

    func testAllIsUnaffectedByAViewThatCannotBeAnswered() {
        var slots = bar
        slots = PinnedSlots(pinning: [BuiltinViews.authoredID, BuiltinViews.blockedID, "no-such-view"],
                            fixed: PinnedSlots.allID, resolving: { $0 != "no-such-view" })
        let readings = SlotReadings.readings(
            slots: slots, pullRequests: [pr(1), pr(2)], openSetComplete: true, evaluations: []
        )
        XCTAssertEqual(readings[PinnedSlots.allID]?.count, 2,
                       "a view with no evaluation must not take the All number away")
        XCTAssertNil(readings[BuiltinViews.blockedID]?.count,
                     "but that view itself has no number")
        XCTAssertNil(readings["no-such-view"], "an unresolvable occupant produces no reading at all")
    }

    func testAllReportsNoNumberWhenTheOpenSetWasNotFullyRead() {
        let readings = SlotReadings.readings(slots: bar, pullRequests: [pr(1)], openSetComplete: false)
        let all = readings[PinnedSlots.allID]
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "incomplete_open_set"])
            tractEmitSlotReading(scope, slot: PinnedSlots.allID, reading: all)
        }
        XCTAssertNil(all?.count, "a partial open set has no total")
        XCTAssertEqual(all?.coverage, .incomplete)
    }

    func testMyPRsCountsAndFiltersDistinctAuthoredPRsThatNeedAction() {
        var ciFailed = pr(1, category: .authored, unreadThread: true)
        ciFailed.ciStatus = .failure
        var readThread = pr(2, category: .authored, unreadThread: true)
        readThread.reviewThreads[0].isRead = true
        let conflict = pr(3, category: .authored, hasBaseConflicts: true)
        var changesRequested = pr(4, category: .authored)
        changesRequested.changesRequestedCount = 1
        var assigned = pr(5, category: .assigned, unreadThread: true)
        assigned.ciStatus = .failure
        var pending = pr(6, category: .authored)
        pending.ciStatus = .pending
        let closed = pr(7, category: .authored, unreadThread: true, state: .closed)

        let readings = SlotReadings.readings(
            slots: bar,
            pullRequests: [ciFailed, ciFailed, readThread, conflict, changesRequested, assigned, pending, closed],
            openSetComplete: true
        )
        let myPRs = readings[BuiltinViews.authoredID]
        let expected = Set((1...4).map { PullRequestIdentity(repository: "owner/repo", number: $0) })
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "my_prs_counts_distinct_actionable"])
            tractEmitSlotReading(scope, slot: BuiltinViews.authoredID, reading: myPRs)
        }
        XCTAssertEqual(myPRs?.count, 4)
        XCTAssertEqual(myPRs?.countedIdentities, expected)
        XCTAssertEqual(myPRs?.filterIdentities, expected)
    }

    func testMyPRsFollowsTheLatestReplyEvenWhenAThreadWasRead() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let firstPage = [
            ReviewComment(id: "c1", author: "reviewer", body: "Please check", createdAt: date),
            ReviewComment(id: "c2", author: "Tester", body: "Checked", createdAt: date.addingTimeInterval(1))
        ]
        var authored = pr(1, category: .authored)
        authored.reviewThreads = [
            ReviewThread(id: "answered", isResolved: false, isOutdated: false, path: nil, line: nil,
                         comments: firstPage, isRead: true),
            ReviewThread(id: "resolved", isResolved: true, isOutdated: false, path: nil, line: nil,
                         comments: firstPage, lastCommentLogin: "reviewer"),
            ReviewThread(id: "outdated", isResolved: false, isOutdated: true, path: nil, line: nil,
                         comments: firstPage, lastCommentLogin: "reviewer")
        ]
        XCTAssertFalse(authored.needsMyAuthoredAttention, "An author's reply hands the thread back to the reviewer")

        authored.reviewThreads[0].lastCommentLogin = "reviewer"
        XCTAssertTrue(authored.needsMyAuthoredAttention, "A new reply past the fetched comment bodies restores action")
        XCTAssertEqual(authored.unreadUnresolvedCount, 0, "Action and local read state are independent")

        authored.reviewThreads[0].lastCommentLogin = "TESTER"
        XCTAssertFalse(authored.needsMyAuthoredAttention)
    }

    func testMyPRsReadsTheLatestReplyFromGitHubWithoutReplacingTheCommentBodies() throws {
        let json = """
        {
          "number": 11, "databaseId": 1101, "title": "Fix the thing",
          "url": "https://github.com/owner/repo/pull/11", "state": "OPEN", "isDraft": false,
          "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-02T00:00:00Z",
          "author": {"login": "tester"}, "repository": {"owner": {"login": "owner"}, "name": "repo"},
          "reviewThreads": {"nodes": [{
            "id": "T1", "isResolved": false, "isOutdated": false,
            "comments": {"nodes": [{
              "id": "C5", "author": {"login": "tester"}, "body": "Fixed", "createdAt": "2026-12-01T12:00:00Z"
            }]},
            "latestReply": {"nodes": [{"author": {"login": "reviewer"}}]}
          }]}
        }
        """
        let node = try JSONDecoder.githubDecoder.decode(GraphQLResponse.PRNode.self, from: Data(json.utf8))
        var authored = try XCTUnwrap(GitHubAPIClient.makeSearchPullRequest(
            from: node, category: .authored, excludeFilter: ""
        ))
        authored.reviewThreads[0].isRead = true
        XCTAssertEqual(authored.reviewThreads[0].latestComment?.body, "Fixed")
        XCTAssertTrue(authored.needsMyAuthoredAttention)
    }

    func testMyPRsConversationUsesTheLatestHumanSpeaker() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let question = IssueCommentSummary(id: "c1", author: "reviewer", body: "Can you check?",
                                           createdAt: date)
        let reply = IssueCommentSummary(id: "c2", author: "tester", body: "Checked",
                                        createdAt: date.addingTimeInterval(1))
        let bot = IssueCommentSummary(id: "c3", author: "ci[bot]", body: "Status updated",
                                      createdAt: date.addingTimeInterval(2))
        XCTAssertTrue(pr(1, category: .authored, conversationComments: [question, bot]).needsMyAuthoredAttention)
        XCTAssertFalse(pr(1, category: .authored, conversationComments: [reply, bot, question]).needsMyAuthoredAttention)
    }

    func testMyPRsKeepsConfirmedActionWhenEarlierConversationCannotBeRead() {
        var unknown = pr(1, category: .authored)
        unknown.earlierConversation = .unavailable
        let pending = SlotReadings.readings(slots: bar, pullRequests: [unknown], openSetComplete: true)
        XCTAssertNil(pending[BuiltinViews.authoredID]?.count)
        XCTAssertEqual(pending[BuiltinViews.authoredID]?.coverage, .incomplete)
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "my_prs_unknown_conversation_has_no_number"])
            tractEmitSlotReading(scope, slot: BuiltinViews.authoredID, reading: pending[BuiltinViews.authoredID])
        }

        let conflict = pr(2, category: .authored, hasBaseConflicts: true)
        let partial = SlotReadings.readings(slots: bar, pullRequests: [unknown, conflict], openSetComplete: true)
        XCTAssertEqual(partial[BuiltinViews.authoredID]?.count, 1)
        XCTAssertEqual(partial[BuiltinViews.authoredID]?.coverage, .incomplete)
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "my_prs_confirmed_action_survives_unknown_conversation"])
            tractEmitSlotReading(scope, slot: BuiltinViews.authoredID, reading: partial[BuiltinViews.authoredID])
        }
        XCTAssertEqual(partial[BuiltinViews.authoredID]?.filterIdentities, [
            PullRequestIdentity(repository: "owner/repo", number: 2)
        ])

        unknown.earlierConversation = .speaker("reviewer")
        let complete = SlotReadings.readings(slots: bar, pullRequests: [unknown, conflict], openSetComplete: true)
        XCTAssertEqual(complete[BuiltinViews.authoredID]?.count, 2)
        XCTAssertEqual(complete[BuiltinViews.authoredID]?.coverage, .known)
    }

    func testReviewsCountsAndFiltersTheSamePRsAndPreservesUnknownEvidence() {
        var assigned = pr(3, category: .assigned, needsReview: true)
        assigned.isAlsoInReviews = true
        let prs = [pr(1, category: .reviewRequest, needsReview: true),
                   pr(2, category: .reviewRequest), assigned, pr(4, needsReview: true)]
        let reading = SlotReadings.readings(slots: bar, pullRequests: prs, openSetComplete: true)
        XCTAssertEqual(reading[BuiltinViews.reviewRequestedID]?.count, 2)
        XCTAssertEqual(reading[BuiltinViews.reviewRequestedID]?.filterIdentities, [
            PullRequestIdentity(repository: "owner/repo", number: 1),
            PullRequestIdentity(repository: "owner/repo", number: 3)
        ])
        let completeItems = SavedViewsRail.items(
            slots: bar, isPreview: false, title: { $0 }, reading: { reading[$0] }, isSubFilterOn: { _ in false }
        )
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "reviews_dedupes_and_filters"])
            tractEmitSlotReading(scope, slot: BuiltinViews.reviewRequestedID, reading: reading[BuiltinViews.reviewRequestedID])
            tractEmitRailItem(scope, item: completeItems.first { $0.title == BuiltinViews.reviewRequestedID })
        }

        var unreadComparison = pr(5, category: .reviewRequest)
        unreadComparison.reviewAttention = .unknown
        let incomplete = SlotReadings.readings(
            slots: bar, pullRequests: prs + [unreadComparison], openSetComplete: true
        )
        XCTAssertEqual(incomplete[BuiltinViews.reviewRequestedID]?.count, 2)
        XCTAssertEqual(incomplete[BuiltinViews.reviewRequestedID]?.coverage, .incomplete)
        XCTAssertEqual(incomplete[BuiltinViews.reviewRequestedID]?.filterIdentities,
                       reading[BuiltinViews.reviewRequestedID]?.filterIdentities)
        let items = SavedViewsRail.items(
            slots: bar, isPreview: false, title: { $0 }, reading: { incomplete[$0] }, isSubFilterOn: { _ in false }
        )
        let reviews = items.first { $0.title == BuiltinViews.reviewRequestedID }
        XCTAssertEqual(reviews?.countText, "2+")
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "reviews_unread_comparison_keeps_confirmed_count"])
            tractEmitSlotReading(scope, slot: BuiltinViews.reviewRequestedID, reading: incomplete[BuiltinViews.reviewRequestedID])
            tractEmitRailItem(scope, item: reviews)
        }
        XCTAssertEqual(reviews?.hasSubFilter, true)
        let unreadOnly = SlotReadings.readings(slots: bar, pullRequests: [unreadComparison], openSetComplete: true)
        XCTAssertNil(unreadOnly[BuiltinViews.reviewRequestedID]?.count)
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "reviews_unread_only_has_no_number"])
            tractEmitSlotReading(scope, slot: BuiltinViews.reviewRequestedID, reading: unreadOnly[BuiltinViews.reviewRequestedID])
        }
    }

    func testASlotReadsOnlyItsOwnViewEvenWhenAnotherViewAnswers() {
        let evaluation = SavedViewEvaluation(
            id: BuiltinViews.blockedID, name: "Blocked", kind: "builtin", scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: nil,
            prs: [SavedViewEvaluationPR(repository: "owner/repo", number: 7, title: "t", authorLogin: "a",
                                        url: URL(string: "https://github.com/owner/repo/pull/7")!,
                                        stageRaw: "blocked", actorRaw: "reviewer", blockers: [],
                                        updatedAt: Date(), mergedAt: nil)],
            membershipKnown: true, progress: nil, incompleteSources: []
        )
        let slots = PinnedSlots(pinning: [BuiltinViews.blockedID], fixed: PinnedSlots.allID,
                                resolving: { _ in true })
        let readings = SlotReadings.readings(
            slots: slots, pullRequests: [pr(1)], openSetComplete: true, evaluations: [evaluation]
        )
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "known_zero"])
            tractEmitSlotReading(scope, slot: BuiltinViews.blockedID, reading: readings[BuiltinViews.blockedID])
        }
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "all_not_affected_by_view"])
            scope.emit("pr.input", ["count": NSNumber(value: 1)])
            tractEmitSlotReading(scope, event: "all.reading", slot: PinnedSlots.allID, reading: readings[PinnedSlots.allID])
            tractEmitSlotReading(scope, event: "view.reading", slot: BuiltinViews.blockedID, reading: readings[BuiltinViews.blockedID])
        }
        XCTAssertEqual(readings[BuiltinViews.blockedID]?.count, 0,
                       "this round answered and nothing in the view is blocking, so zero is a real answer")
        XCTAssertEqual(readings[PinnedSlots.allID]?.count, 1, "All still counts the open set, not the view")
    }
}

extension SlotReadingsTests {
    private func readyPR(_ number: Int, ageHours: Double, now: Date) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: "owner/repo", number: number, title: "t", authorLogin: "a",
            url: URL(string: "https://github.com/owner/repo/pull/\(number))")!,
            stageRaw: PRStage.ready.rawValue, actorRaw: "none", blockers: [],
            updatedAt: now.addingTimeInterval(-ageHours * 3600), mergedAt: nil
        )
    }

    func testReadyCountsEverythingAndFiltersOnlyWhatWaitedTooLong() {
        let now = Date()
        let evaluation = SavedViewEvaluation(
            id: BuiltinViews.readyID, name: "Ready to Merge", kind: "builtin", scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: nil,
            prs: [readyPR(1, ageHours: 2, now: now), readyPR(2, ageHours: 30, now: now)],
            membershipKnown: true, progress: nil, incompleteSources: []
        )
        let slots = PinnedSlots(pinning: [BuiltinViews.readyID], fixed: PinnedSlots.allID,
                                resolving: { _ in true })
        let reading = SlotReadings.readings(
            slots: slots, pullRequests: [], openSetComplete: true, evaluations: [evaluation]
        )[BuiltinViews.readyID]

        XCTAssertEqual(reading?.count, 2, "the number says how much is ready")
        XCTAssertEqual(reading?.filterIdentities.count, 1, "the click keeps only what waited past a day")
        XCTAssertEqual(reading?.hasSubFilter, true, "the two sets differ, and the reading says so")
    }

    func testReadyWithoutAnEvaluationHasNoNumberButKeepsItsShape() {
        let slots = PinnedSlots(pinning: [BuiltinViews.readyID], fixed: PinnedSlots.allID,
                                resolving: { _ in true })
        let reading = SlotReadings.readings(slots: slots, pullRequests: [], openSetComplete: true,
                                            evaluations: [])[BuiltinViews.readyID]
        XCTAssertNil(reading?.count)
        XCTAssertEqual(reading?.coverage, .incomplete)
        XCTAssertEqual(reading?.hasSubFilter, true)
    }
}

// MARK: - Rule-derived membership

final class RuleDerivedViewTests: XCTestCase {
    private func input(_ stage: PRStage, _ kinds: [BlockerKind] = []) -> SavedViewEvaluationInput {
        SavedViewEvaluationInput(
            stageRaw: stage.rawValue, actorRaw: "author",
            blockers: kinds.map { SavedViewAPIBlocker(kind: $0.rawValue, isBlocking: true, severity: 2,
                                                      count: nil, since: nil) }
        )
    }

    private func members(
        of view: String, pool: [(String, SavedViewEvaluationInput)]
    ) -> [String] {
        pool.filter { _, evaluation in
            RuleDerivedView.isMember(viewID: view, stageRaw: evaluation.stageRaw,
                                     blockers: evaluation.blockers)
        }.map(\.0).sorted()
    }

    func testTheSamePoolGivesBlockedAndReadyDifferentMembers() {
        let pool: [(String, SavedViewEvaluationInput)] = [
            ("#1", input(.blocked, [.ciFailed])),
            ("#2", input(.ready)),
            ("#3", input(.inReview, [.unassignedReview])),
            ("#4", input(.draft))
        ]
        XCTAssertEqual(members(of: BuiltinViews.blockedID, pool: pool), ["#1"])
        XCTAssertEqual(members(of: BuiltinViews.readyID, pool: pool), ["#2"])
        XCTAssertNotEqual(members(of: BuiltinViews.blockedID, pool: pool),
                          members(of: BuiltinViews.readyID, pool: pool),
                          "one pool, two views, two different answers")
    }

    func testCIFailingIsABlockerKindNotAStage() {
        let pool: [(String, SavedViewEvaluationInput)] = [
            ("#1", input(.inReview, [.ciFailed])),
            ("#2", input(.inReview, [.unresolvedThreads])),
            ("#3", input(.blocked, [.mergeConflict]))
        ]
        XCTAssertEqual(members(of: BuiltinViews.ciFailingID, pool: pool), ["#1"],
                       "a failing check decides this view wherever the pull request sits")
    }

    func testUnassignedIsItsOwnBlockerKind() {
        let pool: [(String, SavedViewEvaluationInput)] = [
            ("#1", input(.inReview, [.unassignedReview])),
            ("#2", input(.inReview, [.unresolvedThreads]))
        ]
        XCTAssertEqual(members(of: BuiltinViews.unassignedID, pool: pool), ["#1"])
    }

    func testDraftsAreAStageOfTheirOwn() {
        let pool: [(String, SavedViewEvaluationInput)] = [
            ("#1", input(.draft)),
            ("#2", input(.inReview))
        ]
        XCTAssertEqual(members(of: BuiltinViews.draftsID, pool: pool), ["#1"])
    }

    func testASectionViewIsNotRuleDerived() {
        XCTAssertFalse(RuleDerivedView.ids.contains(BuiltinViews.authoredID))
        XCTAssertFalse(RuleDerivedView.isMember(viewID: BuiltinViews.authoredID, stageRaw: PRStage.blocked.rawValue, blockers: []),
                       "a section view's members come from its section, never from these rules")
    }
}

extension SlotReadingsTests {
    func testABlockedViewOpensOnlyTheRowsSomethingIsBlocking() {
        func member(_ number: Int, blocking: Bool) -> SavedViewEvaluationPR {
            SavedViewEvaluationPR(
                repository: "owner/repo", number: number, title: "t", authorLogin: "a",
                url: URL(string: "https://github.com/owner/repo/pull/\(number))")!,
                stageRaw: PRStage.blocked.rawValue, actorRaw: "author",
                blockers: blocking
                    ? [SavedViewAPIBlocker(kind: BlockerKind.mergeConflict.rawValue, isBlocking: true,
                                           severity: 3, count: nil, since: nil)]
                    : [SavedViewAPIBlocker(kind: BlockerKind.unresolvedThreads.rawValue, isBlocking: false,
                                           severity: 1, count: nil, since: nil)],
                updatedAt: Date(), mergedAt: nil
            )
        }
        let evaluation = SavedViewEvaluation(
            id: BuiltinViews.blockedID, name: "Blocked", kind: "builtin", scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: nil,
            prs: [member(1, blocking: true), member(2, blocking: false)],
            membershipKnown: true, progress: nil, incompleteSources: []
        )
        let slots = PinnedSlots(pinning: [BuiltinViews.blockedID], fixed: PinnedSlots.allID,
                                resolving: { _ in true })
        let reading = SlotReadings.readings(slots: slots, pullRequests: [], openSetComplete: true,
                                            evaluations: [evaluation])[BuiltinViews.blockedID]
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "narrowed_blocked"])
            tractEmitSlotReading(scope, slot: BuiltinViews.blockedID, reading: reading)
        }
        XCTAssertEqual(reading?.count, 1,
                       "except for Ready the number is the matched set: what something blocks")
        XCTAssertEqual(reading?.filterIdentities.count, 1, "and the click keeps the same set")
        XCTAssertEqual(reading?.hasSubFilter, true)
    }

    func testACIFailingViewNarrowsToItsOwnBlockerKind() {
        func member(_ number: Int, _ kind: BlockerKind) -> SavedViewEvaluationPR {
            SavedViewEvaluationPR(
                repository: "owner/repo", number: number, title: "t", authorLogin: "a",
                url: URL(string: "https://github.com/owner/repo/pull/\(number))")!,
                stageRaw: PRStage.inReview.rawValue, actorRaw: "author",
                blockers: [SavedViewAPIBlocker(kind: kind.rawValue, isBlocking: true, severity: 2,
                                               count: nil, since: nil)],
                updatedAt: Date(), mergedAt: nil
            )
        }
        let evaluation = SavedViewEvaluation(
            id: BuiltinViews.ciFailingID, name: "CI Failing", kind: "builtin", scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: nil,
            prs: [member(1, .ciFailed), member(2, .mergeConflict)],
            membershipKnown: true, progress: nil, incompleteSources: []
        )
        let slots = PinnedSlots(pinning: [BuiltinViews.ciFailingID], fixed: PinnedSlots.allID,
                                resolving: { _ in true })
        let reading = SlotReadings.readings(slots: slots, pullRequests: [], openSetComplete: true,
                                            evaluations: [evaluation])[BuiltinViews.ciFailingID]
        XCTAssertEqual(reading?.count, 1,
                       "a conflict is not a failing check, whatever view it sits in")
        XCTAssertEqual(reading?.filterIdentities.count, 1)
    }
}

/// A gap in a source a view never reads must not hide that view's number, and a gap in a source it
/// does read must. The pair matters: proving only the first would let a rule that never hides
/// anything pass, and proving only the second would let a rule that hides everything pass.
final class SlotReadingGapRelevanceTests: XCTestCase {
    private func blockedPR(_ number: Int) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: "owner/repo", number: number, title: "PR \(number)", authorLogin: "a",
            url: URL(string: "https://github.com/owner/repo/pull/\(number)")!,
            stageRaw: "blocked", actorRaw: "reviewer",
            blockers: [SavedViewAPIBlocker(kind: "ci_failed", isBlocking: true, severity: 2,
                                           count: nil, since: nil)],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), mergedAt: nil
        )
    }

    private func evaluation(
        id: String,
        prs: [SavedViewEvaluationPR],
        gaps: [String],
        membershipKnown: Bool = true
    ) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id, name: id, kind: "builtin", scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: nil, prs: prs,
            membershipKnown: membershipKnown, progress: nil, incompleteSources: gaps
        )
    }

    private func reading(
        _ id: String, gaps: [String], openSetComplete: Bool = true, prs: [SavedViewEvaluationPR]? = nil
    ) -> SlotReading? {
        let slots = PinnedSlots(pinning: [id], fixed: PinnedSlots.allID, resolving: { _ in true })
        let view = evaluation(id: id, prs: prs ?? [blockedPR(1)], gaps: gaps)
        return SlotReadings.readings(slots: slots, pullRequests: [], openSetComplete: openSetComplete,
                                     evaluations: [view])[id]
    }

    func testCIFailingKeepsItsCountWhenUnrelatedSourcesAreMissing() {
        let reading = reading(BuiltinViews.ciFailingID, gaps: ["timeline", "conversationComments", "reviews"])
        TractEvidence.record("ghpr.saved_view_counts") { scope in
            scope.emit("scenario.begin", ["name": "irrelevant_gap_keeps_number"])
            tractEmitSlotReading(scope, slot: BuiltinViews.ciFailingID, reading: reading)
        }
        XCTAssertEqual(reading?.count, 1)
        XCTAssertEqual(reading?.coverage, .known)
    }

    func testCIFailingWithholdsItsCountWhenEligibilityOrChecksAreMissing() {
        for source in ["header", "ci"] {
            let reading = reading(BuiltinViews.ciFailingID, gaps: ["timeline", source])
            TractEvidence.record("ghpr.saved_view_counts") { scope in
                scope.emit("scenario.begin", ["name": "gap_hides_number"])
                tractEmitSlotReading(scope, slot: BuiltinViews.ciFailingID, reading: reading)
            }
            XCTAssertNil(reading?.count)
            XCTAssertEqual(reading?.coverage, .incomplete)
        }
    }

    func testFullRuleCountsWithholdTheirCountWhenSLASourcesAreMissing() {
        for id in [BuiltinViews.blockedID, BuiltinViews.readyID, BuiltinViews.unassignedID, "custom-view"] {
            XCTAssertNil(reading(id, gaps: ["timeline"])?.count)
        }
        XCTAssertNil(reading(BuiltinViews.draftsID, gaps: ["conversationComments"])?.count)
    }

    func testAnIncompleteOpenSetHidesEveryNumberEvenWithNoGaps() {
        let reading = reading(BuiltinViews.blockedID, gaps: [], openSetComplete: false)
        XCTAssertNil(reading?.count)
        XCTAssertEqual(reading?.coverage, .incomplete)
    }

}

/// The one milestone field: a number or a title, with the lookup and the refusals that keep a
/// view from saving as something that can never match.
@MainActor
final class MilestoneIdentifierTests: XCTestCase {
    private func store(with definitions: [SavedViewDefinition] = []) -> SavedViewsStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("milestone-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = SavedViewsStore(directory: directory)
        _ = try? store.applyViews(definitions, expectedRevision: 0)
        return store
    }

    private func milestoneDefinition(
        id: String = "release", name: String = "Release", title: String = "api-2.4.1", number: Int? = 42
    ) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id, name: name, kind: .milestone,
            source: SavedViewSource(milestone: MilestoneBinding(repo: "SampleOrg/sampleorg", title: title, number: number))
        )
    }

    func testANumberWithNoKnownTitleIsRefused() {
        let draft = SavedViewDraft(
            name: "Release", kind: .milestone, milestoneRepo: "SampleOrg/sampleorg", milestoneIdentifier: "42"
        )

        guard case .invalid(let issues) = SavedViewsDraftValidator.validate(draft, existing: nil) else {
            return XCTFail("a number with no title cannot be a milestone view yet")
        }
        XCTAssertTrue(issues.contains(.milestoneNumberUnresolved(42)))
    }

    func testATypedTitleSavesItselfWithoutAnyLookup() {
        var lookups = 0
        let model = SettingsViewsModel(store: store(), milestoneResolver: { _, _ in
            lookups += 1
            return .success("unused")
        })
        model.beginNewView(kind: .milestone)
        model.editor?.name = "Release"
        model.editor?.milestoneRepo = "SampleOrg/sampleorg"
        model.editor?.milestoneIdentifier = "api-2.4.1"

        model.commitEditing()

        XCTAssertNil(model.editor, "a title is the fact filtering compares, so nothing was missing")
        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.source.milestone?.title, "api-2.4.1")
        XCTAssertNil(saved?.source.milestone?.number, "a title alone names no number")
        XCTAssertEqual(lookups, 0)
    }

    /// Renaming a view is not a milestone edit. The stored title and number must come back
    /// untouched, and no read may be attempted — this has to work with no network at all.
    func testRenamingAViewKeepsItsMilestoneTitleAndNumber() {
        var lookups = 0
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition(name: "Old name")]),
                                       milestoneResolver: { _, _ in
            lookups += 1
            return .failure(.init("the test must not read the network"))
        })

        model.beginEdit("release")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "api-2.4.1")
        model.editor?.name = "New name"
        model.commitEditing()

        XCTAssertNil(model.editor)
        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.name, "New name")
        XCTAssertEqual(saved?.source.milestone?.title, "api-2.4.1")
        XCTAssertEqual(saved?.source.milestone?.number, 42)
        XCTAssertEqual(lookups, 0, "the identifier did not change, so nothing needed looking up")
    }

    /// A number was read in one repository. Changing the repository to another one where the same
    /// title exists names a different milestone, so the number cannot come with it — keeping it
    /// would point the counters at the other repository's milestone.
    func testChangingTheRepositoryDropsATextResolvedNumber() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))

        model.beginEdit("release")
        model.editor?.milestoneRepo = "SampleOrg/other"
        model.commitEditing()

        XCTAssertNil(model.editor)
        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.source.milestone?.repo, "SampleOrg/other")
        XCTAssertEqual(saved?.source.milestone?.title, "api-2.4.1", "the title is still what filtering compares")
        XCTAssertNil(saved?.source.milestone?.number, "42 was read in SampleOrg/sampleorg, not in SampleOrg/other")
    }

    /// The same, for digits: `42` means nothing until it is looked up in the repository that is now
    /// named, so the view is refused (and asks for a lookup) instead of silently carrying 42 over.
    func testATypedNumberIsRefusedAfterTheRepositoryChanges() {
        var draft = SavedViewDraft(
            name: "Release", kind: .milestone,
            milestoneRepo: "SampleOrg/sampleorg", milestoneIdentifier: "42",
            milestoneTitle: "api-2.4.1", milestoneNumber: 42
        )
        guard case .ok = SavedViewsDraftValidator.validate(draft, existing: nil) else {
            return XCTFail("42 was resolved in SampleOrg/sampleorg, so this draft is valid as it stands")
        }

        draft.milestoneRepo = "SampleOrg/other"
        guard case .invalid(let issues) = SavedViewsDraftValidator.validate(draft, existing: nil) else {
            return XCTFail("42 was never looked up in SampleOrg/other")
        }
        XCTAssertTrue(issues.contains(.milestoneNumberUnresolved(42)))

        // A fresh lookup for the new repository is what makes it valid again, with that
        // repository's number.
        draft.milestoneResolvedFor = SavedViewDraft.milestoneResolutionKey(
            repo: "SampleOrg/other", identifier: "42"
        )
        draft.milestoneNumber = 7
        guard case .ok(let definition, _) = SavedViewsDraftValidator.validate(draft, existing: nil) else {
            return XCTFail("a number looked up in the named repository is an answer")
        }
        XCTAssertEqual(definition.source.milestone?.number, 7)
        XCTAssertEqual(definition.source.milestone?.repo, "SampleOrg/other")
    }

    /// The suggestions answer for the repository the field names, so they change with it; and
    /// because a suggestion is a title, taking one drops a number that belonged to the old title.
    func testSuggestionsFollowTheRepositoryAndFillingOneDropsTheOldNumber() {
        let model = SettingsViewsModel(
            store: store(with: [milestoneDefinition()]),
            milestoneSuggestions: { repo in
                repo.lowercased() == "sampleorg/other" ? ["api-2.4.1", "api-2.5.0"] : []
            }
        )

        model.beginEdit("release")
        XCTAssertEqual(model.milestoneSuggestions, [], "nothing has been collected for SampleOrg/sampleorg")

        // The field is the way in: the repository has to be typed and confirmed before anything is
        // offered for it, which is the same gate the person goes through.
        model.setMilestoneRepositoryName("other")
        model.confirmMilestoneRepository()
        XCTAssertEqual(model.editor?.milestoneRepo, "SampleOrg/other")
        XCTAssertEqual(model.milestoneSuggestions, ["api-2.4.1", "api-2.5.0"],
                       "the list is for the repository the field names now")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "",
                       "the milestone chosen for the previous repository went with it")

        model.chooseMilestoneSuggestion("api-2.5.0")
        model.commitEditing()

        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.source.milestone?.title, "api-2.5.0")
        XCTAssertNil(saved?.source.milestone?.number, "a title-only choice cannot keep 42")
    }

    /// A milestone's title can itself be digits (`2026`). Choosing it is a title choice, not a
    /// number to look up, so it must save as that title — and keep doing so when the saved view is
    /// reopened, where the field is loaded from the stored title with no lookup behind it.
    func testASuggestionWhoseTitleIsDigitsSavesAndReopensAsATitle() {
        let model = SettingsViewsModel(
            store: store(),
            milestoneSuggestions: { _ in ["2026"] }
        )
        model.beginNewView(kind: .milestone)
        model.editor?.name = "Release"
        model.editor?.milestoneRepo = "SampleOrg/sampleorg"

        model.chooseMilestoneSuggestion("2026")
        XCTAssertFalse(model.editorIssues.contains(.milestoneNumberUnresolved(2026)),
                       "the suggestion names a title, so nothing is waiting to be looked up")
        XCTAssertEqual(model.editor?.resolvedNumberForDisplay, nil,
                       "a title that looks like digits holds no number to display")
        XCTAssertEqual(model.milestoneLookup, .idle, "and the field must not announce a #2026")
        model.commitEditing()

        XCTAssertNil(model.editor, "the draft saved")
        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.source.milestone?.title, "2026")
        XCTAssertNil(saved?.source.milestone?.number, "a title is not a number, even when it looks like one")

        // Reopening reads the stored title back into the one field, which now holds digits again.
        model.beginEdit("release")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "2026")
        XCTAssertFalse(model.editorIssues.contains(.milestoneNumberUnresolved(2026)),
                       "the stored title still answers for itself on reopen")
        XCTAssertEqual(model.editor?.resolvedNumberForDisplay, nil)
        XCTAssertEqual(model.milestoneLookup, .idle, "reopening does not invent a number either")
        model.commitEditing()

        let reopened = model.draft.first { $0.id == "release" }
        XCTAssertEqual(reopened?.source.milestone?.title, "2026")
        XCTAssertNil(reopened?.source.milestone?.number)
    }

    /// The other half of the same rule: a view that really did store a number keeps showing it when
    /// it is reopened, even though its field now holds a title (which is not digits).
    func testAReopenedNumberStillShowsItsNumber() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))

        model.beginEdit("release")

        XCTAssertEqual(model.editor?.resolvedNumberForDisplay, 42)
        XCTAssertEqual(model.milestoneLookup, .resolved(42, title: "api-2.4.1"))
        XCTAssertEqual(model.editor?.currentMilestoneResolutionKey, model.editor?.milestoneResolvedFor,
                       "the stored answer belongs to this repository and identifier")
    }

    // MARK: - The preview explains itself whenever it is not the whole answer

    private func evaluation(
        kind: String = "search",
        membershipKnown: Bool = true,
        incompleteSources: [String] = []
    ) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: "preview", name: "Preview", kind: kind, scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: nil,
            prs: [SavedViewEvaluationPR(
                repository: "SampleOrg/sampleorg", number: 1, title: "A PR",
                authorLogin: "author", url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/1")!,
                stageRaw: "ready", actorRaw: "author", blockers: [],
                updatedAt: Date(timeIntervalSince1970: 1_713_666_000), mergedAt: nil
            )],
            membershipKnown: membershipKnown,
            progress: nil,
            incompleteSources: incompleteSources
        )
    }

    /// `preview-incomplete` is only a faithful name while an incomplete preview always has its
    /// explanation: the editor draws the note as the warning, and falls back to a generic line only
    /// if a note ever goes missing. This is the assertion that keeps that fallback from becoming
    /// the silent state it exists to prevent.
    func testAnIncompletePreviewAlwaysCarriesItsExplanation() {
        let model = SettingsViewsModel(
            store: store(),
            previewProvider: { [self] _, _, _ in evaluation(membershipKnown: false) }
        )
        model.beginNewView(kind: .search)
        model.editor?.name = "Preview"
        model.editor?.query = "is:pr"

        model.requestPreview()

        XCTAssertEqual(model.preview?.isComplete, false, "the fixture answers an unknown membership")
        XCTAssertEqual(model.preview?.total, nil, "and an unknown total is not zero")
        XCTAssertNotNil(model.previewNote, "an incomplete answer always says why")
    }

    /// The reverse control: a complete answer may still carry a note, and here is the case that
    /// makes it necessary — a title-only milestone never has counters, so its note is a permanent
    /// fact rather than a warning. Anything that ties the note to incompleteness would drop it.
    func testACompleteTitleOnlyMilestoneStillExplainsItsMissingProgress() {
        let model = SettingsViewsModel(
            store: store(),
            previewProvider: { [self] _, _, _ in evaluation(kind: "milestone") }
        )
        model.beginNewView(kind: .milestone)
        model.editor?.name = "Release"
        model.editor?.milestoneRepo = "SampleOrg/sampleorg"
        model.editor?.milestoneIdentifier = "api-2.4.1"

        model.requestPreview()

        XCTAssertEqual(model.preview?.isComplete, true, "nothing is missing from this answer")
        XCTAssertNotNil(model.previewNote, "but the view still cannot report progress without a number")
    }

    /// Two fields the local filter does not read are no longer drawn. Their values still belong to
    /// the view, so a rename must carry them: dropping them would silently change what an existing
    /// view says the moment someone fixed a typo in its name.
    ///
    /// The seeded values are deliberately **not** the defaults: `includeMerged` defaults to `true`
    /// and `additionalQuery` to empty, so a draft that lost them would still answer with the
    /// defaults and the assertion could never fail.
    func testRenamingAViewKeepsItsUnusedMilestoneFilters() {
        var definition = milestoneDefinition(name: "Old name")
        definition.source.milestone?.includeMerged = false
        definition.source.milestone?.additionalQuery = "label:do-not-merge"
        let model = SettingsViewsModel(store: store(with: [definition]))

        model.beginEdit("release")
        model.editor?.name = "New name"
        model.commitEditing()

        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.name, "New name")
        XCTAssertEqual(saved?.source.milestone?.includeMerged, false,
                       "the filter the page no longer draws keeps its value")
        XCTAssertEqual(saved?.source.milestone?.additionalQuery, "label:do-not-merge")
    }

    func testATypedNumberIsLookedUpBeforeItCanBeSaved() async throws {
        let model = SettingsViewsModel(store: store(), milestoneResolver: { repo, number in
            XCTAssertEqual(repo, "SampleOrg/sampleorg")
            XCTAssertEqual(number, 42)
            return .success("api-2.4.1")
        })
        model.beginNewView(kind: .milestone)
        model.editor?.name = "Release"
        model.editor?.milestoneRepo = "SampleOrg/sampleorg"
        model.editor?.milestoneIdentifier = "42"

        model.commitEditing()
        XCTAssertNotNil(model.editor, "the number is refused until its title arrives")
        XCTAssertTrue(model.editorIssues.contains(.milestoneNumberUnresolved(42)))

        for _ in 0..<200 where model.editor?.milestoneTitle == nil {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        XCTAssertEqual(model.editor?.milestoneTitle, "api-2.4.1")
        model.commitEditing()
        XCTAssertNil(model.editor)
        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.source.milestone?.title, "api-2.4.1")
        XCTAssertEqual(saved?.source.milestone?.number, 42)
    }

    /// The preview's `0 of 0 fetched, total unknown` was a true answer to the wrong question. A
    /// title-only milestone never gets counters — they are keyed by number — so the page says that
    /// instead of implying a refresh will supply them.
    func testATitleOnlyMilestonePreviewSaysProgressIsNotCounted() {
        let model = SettingsViewsModel(store: store()) { definition, _, _ in
            SavedViewEvaluation(
                id: definition.id,
                name: definition.name,
                kind: definition.kind.rawValue,
                scope: definition.scope.rawValue,
                isPinned: false,
                isHidden: false,
                lastSyncedAt: nil,
                prs: [],
                membershipKnown: true,
                progress: nil,
                incompleteSources: []
            )
        }
        model.beginNewView(kind: .milestone)
        model.editor?.name = "Release"
        model.editor?.milestoneRepo = "SampleOrg/sampleorg"
        model.editor?.milestoneIdentifier = "api-2.4.1"

        model.requestPreview()

        XCTAssertNotNil(model.preview)
        XCTAssertEqual(model.previewNote?.contains("not counted"), true,
                       "a title-only milestone has no counters, and no refresh will change that")
    }

    /// The editor shows the stored `owner/name` as two fields. Changing the organization keeps the
    /// repository *name* — it is still a name, only whose it is changed — and drops the milestone
    /// that was chosen for the repository the person left.
    func testChangingTheOrganizationKeepsTheNameAndDropsTheChosenMilestone() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))
        model.beginEdit("release")
        XCTAssertEqual(model.milestoneOrganization, "SampleOrg")
        XCTAssertEqual(model.milestoneRepositoryName, "sampleorg")

        model.setMilestoneOrganization("acme")

        XCTAssertEqual(model.editor?.milestoneRepo, "acme/sampleorg",
                       "one stored owner/name, written through both fields")
        XCTAssertEqual(model.milestoneOrganization, "acme")
        XCTAssertEqual(model.milestoneRepositoryName, "sampleorg")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "",
                       "the milestone chosen in SampleOrg/sampleorg must not survive under acme/sampleorg")
        XCTAssertNil(model.editor?.milestoneTitle)
        XCTAssertNil(model.editor?.milestoneNumber)
    }

    /// A pasted `owner/name` still fills both halves, so the two fields together accept what the
    /// one field used to.
    func testARepositoryPastedWithItsOwnerFillsBothFieldsAndDropsTheMilestone() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))
        model.beginEdit("release")

        model.setMilestoneRepositoryName("acme/client")

        XCTAssertEqual(model.milestoneOrganization, "acme")
        XCTAssertEqual(model.milestoneRepositoryName, "client")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "")
    }

    func testABareRepositoryNameAppendsToTheOrganizationAlreadyChosen() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))
        model.beginEdit("release")

        model.setMilestoneRepositoryName("client")

        XCTAssertEqual(model.editor?.milestoneRepo, "SampleOrg/client")
    }

    /// Fixing the capitalisation of an owner is not a different repository, so it must not throw
    /// away the milestone the person already resolved.
    func testACaseOnlyChangeLeavesTheChosenMilestoneAlone() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))
        model.beginEdit("release")

        model.setMilestoneOrganization("sampleorg")

        XCTAssertEqual(model.milestoneOrganization, "sampleorg")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "api-2.4.1")
        XCTAssertEqual(model.editor?.milestoneNumber, 42)
    }

    /// The repository list belongs to the organization above it, so it is empty until that field
    /// has an answer and follows it afterwards.
    /// With no provider at all — signed out, offline, or a build without the app wiring — the two
    /// fields are still plain text fields and every value typed into them commits.
    func testTheFieldsStillTakeTypedValuesWhenNothingCanBeSuggested() {
        let model = SettingsViewsModel(store: store())
        model.beginNewView(kind: .milestone)
        model.editor?.name = "Release"

        XCTAssertEqual(model.milestoneOrganizationSuggestions, [])
        XCTAssertEqual(model.milestoneRepositorySuggestions, [])

        model.setMilestoneOrganization("acme")
        model.setMilestoneRepositoryName("client")
        model.editor?.milestoneIdentifier = "api-2.4.1"
        model.commitEditing()

        XCTAssertNil(model.editor, "typed values are valid without any suggestion behind them")
        let saved = model.draft.first { $0.id == "release" }
        XCTAssertEqual(saved?.source.milestone?.repo, "acme/client")
        XCTAssertEqual(saved?.source.milestone?.title, "api-2.4.1")
    }

    func testRepositorySuggestionsFollowTheOrganizationField() {
        let model = SettingsViewsModel(
            store: store(),
            milestoneOrganizations: { ["SampleOrg", "acme"] },
            milestoneRepositories: { organization in
                organization.lowercased() == "sampleorg" ? ["SampleOrg/sampleorg", "SampleOrg/client"] : ["acme/alpha"]
            }
        )
        model.beginNewView(kind: .milestone)

        XCTAssertEqual(model.milestoneOrganizationSuggestions, ["SampleOrg", "acme"])
        XCTAssertEqual(model.milestoneRepositorySuggestions, [],
                       "no organization yet, so there is nothing to narrow")

        model.setMilestoneOrganization("SampleOrg")
        XCTAssertEqual(model.milestoneRepositorySuggestions, ["SampleOrg/sampleorg", "SampleOrg/client"])

        model.setMilestoneOrganization("acme")
        XCTAssertEqual(model.milestoneRepositorySuggestions, ["acme/alpha"])
    }

    /// Clearing the organization clears the repository with it. Keeping the bare name behind was the
    /// regression: `joined(organization: "", name: "sampleorg")` is just `"sampleorg"`, which the getter then
    /// read back as an organization, so the field could never be emptied.
    func testClearingTheOrganizationAlsoClearsTheRepository() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))
        model.beginEdit("release")
        XCTAssertEqual(model.milestoneOrganization, "SampleOrg")
        XCTAssertEqual(model.milestoneRepositoryName, "sampleorg")

        model.setMilestoneOrganization("")

        XCTAssertEqual(model.editor?.milestoneRepo, "", "an owner/name was stored; both halves went")
        XCTAssertEqual(model.milestoneOrganization, "")
        XCTAssertEqual(model.milestoneRepositoryName, "")
        XCTAssertEqual(model.editor?.milestoneIdentifier, "",
                       "the milestone belonged to the repository that was just cleared")
        XCTAssertFalse(model.isMilestoneRepositoryConfirmed)
    }

    /// Typing a repository name while no organization is chosen stores nothing: the field is
    /// disabled in that state, and a bare name would read back as an organization.
    func testARepositoryNameWithNoOrganizationIsNotStoredAlone() {
        let model = SettingsViewsModel(store: store())
        model.beginNewView(kind: .milestone)

        model.setMilestoneRepositoryName("client")

        XCTAssertEqual(model.editor?.milestoneRepo, "")
        XCTAssertEqual(model.milestoneOrganization, "")
        XCTAssertEqual(model.milestoneRepositoryName, "")
    }

    /// A pasted `owner/name` fills both halves from whichever of the two fields received it.
    func testPastingOwnerAndNameIntoTheOrganizationFieldFillsBothHalves() {
        let model = SettingsViewsModel(store: store())
        model.beginNewView(kind: .milestone)

        model.setMilestoneOrganization("acme/client")

        XCTAssertEqual(model.milestoneOrganization, "acme")
        XCTAssertEqual(model.milestoneRepositoryName, "client")
    }

    /// Switching the owner keeps the repository *name* on screen, but the pair is new: nothing is
    /// offered or looked up for it until the person confirms the repository under that owner.
    func testSwitchingTheOrganizationRequiresTheRepositoryToBeConfirmedAgain() {
        let model = SettingsViewsModel(store: store(with: [milestoneDefinition()]))
        model.beginEdit("release")
        XCTAssertTrue(model.isMilestoneRepositoryConfirmed,
                      "a repository read from the saved file was already chosen")

        model.setMilestoneOrganization("acme")

        XCTAssertEqual(model.milestoneRepositoryName, "sampleorg")
        XCTAssertFalse(model.isMilestoneRepositoryConfirmed)

        model.confirmMilestoneRepository()
        XCTAssertTrue(model.isMilestoneRepositoryConfirmed)
    }

    /// A half-typed pair confirms nothing: there is no repository to ask about yet.
    func testConfirmingWithNoRepositoryNameConfirmsNothing() {
        let model = SettingsViewsModel(store: store())
        model.beginNewView(kind: .milestone)
        model.setMilestoneOrganization("acme")

        model.confirmMilestoneRepository()

        XCTAssertFalse(model.isMilestoneRepositoryConfirmed)
    }

    /// The milestone list follows the confirmed repository, not the text: switching the owner stops
    /// it, confirming under the new owner starts it again, and a case-only edit changes nothing.
    func testTheMilestoneListWaitsForTheRepositoryToBeConfirmed() {
        let model = SettingsViewsModel(
            store: store(with: [milestoneDefinition()]),
            milestoneSuggestions: { repo in
                repo.lowercased() == "sampleorg/sampleorg" ? ["api-2.4.1"] : ["acme-release"]
            }
        )
        model.beginEdit("release")
        XCTAssertEqual(model.milestoneSuggestions, ["api-2.4.1"])

        model.setMilestoneOrganization("acme")
        XCTAssertEqual(model.milestoneSuggestions, [],
                       "acme/sampleorg has not been confirmed, so nothing is offered for it")

        model.confirmMilestoneRepository()
        XCTAssertEqual(model.milestoneSuggestions, ["acme-release"])

        model.setMilestoneOrganization("ACME")
        XCTAssertEqual(model.milestoneSuggestions, ["acme-release"],
                       "fixing capitalisation does not make the repository a different one")
    }

    private func directory(
        organizations: @escaping () async throws -> [String] = { [] },
        teams: @escaping (String) async throws -> [String] = { _ in [] },
        milestones: @escaping (String) async throws -> [OpenMilestone] = { _ in [] },
        scope: @escaping () -> String = { "account-a" }
    ) -> InputDirectory {
        InputDirectory(
            readers: InputDirectory.Readers(
                organizations: organizations,
                teams: teams,
                milestones: milestones
            ),
            scope: scope
        )
    }

    /// Switching accounts must not show the previous account's directory — not before the new
    /// account has read anything, and not when that read fails either.
    func testSwitchingAccountsNeverShowsThePreviousAccountsDirectory() async throws {
        var scope = "account-a"
        var failSecondAccount = false
        let directory = directory(
            organizations: {
                if failSecondAccount { throw InputDirectoryFailure("offline") }
                return scope == "account-a" ? ["SampleOrg"] : ["acme"]
            },
            scope: { scope }
        )
        let model = SettingsViewsModel(
            store: store(),
            milestoneOrganizations: { [] },
            directory: directory
        )
        model.beginNewView(kind: .milestone)

        for _ in 0..<200 where !directory.current.organizationsLoaded {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(model.milestoneOrganizationSuggestions, ["SampleOrg"])

        scope = "account-b"
        XCTAssertEqual(model.milestoneOrganizationSuggestions, [],
                       "before B has read anything, A's organizations are not offered")

        failSecondAccount = true
        model.refreshDirectoryOrganizations()
        for _ in 0..<200 where model.directoryBusy {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(model.milestoneOrganizationSuggestions, [],
                       "a failed read for B leaves the field with nothing from A")
        XCTAssertEqual(model.directoryNotice?.contains("offline"), true)

        failSecondAccount = false
        model.refreshDirectoryOrganizations()
        for _ in 0..<200 where model.directoryBusy {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(model.milestoneOrganizationSuggestions, ["acme"])
    }

    /// A repository whose milestones were already read gets them back after the person switched to
    /// another repository and back: the candidates read the cache for the repository named now.
    func testSwitchingBackToAReadRepositoryOffersItsMilestonesAgain() async {
        let directory = directory(milestones: { repo in
            repo.lowercased() == "sampleorg/sampleorg"
                ? [OpenMilestone(title: "api-2.4.1", number: 42)]
                : [OpenMilestone(title: "client-1", number: 7)]
        })
        _ = await directory.openMilestones(in: "SampleOrg/sampleorg")
        _ = await directory.openMilestones(in: "SampleOrg/client")

        let model = SettingsViewsModel(
            store: store(),
            milestoneSuggestions: { _ in [] },
            directory: directory
        )
        model.beginNewView(kind: .milestone)
        model.setMilestoneOrganization("SampleOrg")
        model.setMilestoneRepositoryName("sampleorg")
        model.confirmMilestoneRepository()
        XCTAssertEqual(model.milestoneSuggestions, ["api-2.4.1"])

        model.setMilestoneRepositoryName("client")
        model.confirmMilestoneRepository()
        XCTAssertEqual(model.milestoneSuggestions, ["client-1"])

        model.setMilestoneRepositoryName("sampleorg")
        model.confirmMilestoneRepository()
        XCTAssertEqual(model.milestoneSuggestions, ["api-2.4.1"],
                       "a repository read a minute ago comes back with its own milestones")
    }
}
