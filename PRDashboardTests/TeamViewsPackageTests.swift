import XCTest
@testable import PRDashboard

final class TeamViewsPackageTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("team-package-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func store() -> SavedViewsStore { SavedViewsStore(directory: directory) }

    private func searchView(
        id: String,
        name: String = "团队视图",
        pinned: Bool = false,
        hidden: Bool = false,
        scope: SavedViewScope = .personal
    ) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id,
            name: name,
            kind: .search,
            scope: scope,
            source: SavedViewSource(query: "org:SampleOrg is:pr is:open"),
            blockerRules: ViewBlockerRules(staleHours: 24),
            display: ViewDisplay(pinned: pinned, groupBy: .repo, sortBy: .createdAsc),
            refreshPolicy: ViewRefreshPolicy(mode: .background, intervalSeconds: 600, maxItems: 30),
            notifications: ViewNotificationSettings(mode: .digest, triggers: [.ciFailed]),
            isHidden: hidden
        )
    }

    private func packageData(_ views: [SavedViewDefinition]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let envelope = Package(version: 1, views: views)
        return try encoder.encode(envelope)
    }

    private struct Package: Encodable {
        var version: Int
        var views: [SavedViewDefinition]
    }

    // MARK: - Export

    func testExportKeepsOnlyShareableFields() throws {
        var document = store().load().document
        document.views.append(searchView(id: "shared", pinned: true, hidden: true, scope: .teamImported))
        let data = try TeamViewsPackage.export(document, viewIDs: ["shared"])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(json.contains("\"shared\""))
        XCTAssertTrue(json.contains("\"groupBy\""))
        XCTAssertFalse(json.contains("pinToMenuBar"), "pinning is a local preference")
        XCTAssertFalse(json.contains("shortcutIndex"))
        XCTAssertFalse(json.contains("refreshPolicy"), "refresh quota stays local")
        XCTAssertFalse(json.contains("notifications"), "reminders are forced off on import")
        XCTAssertFalse(json.contains("badgePolicy"))
        XCTAssertFalse(json.contains("\"scope\""))
        XCTAssertFalse(json.contains("\"isHidden\""))
    }

    func testExportRefusesBuiltinsAndEmptySelections() throws {
        var document = store().load().document
        XCTAssertThrowsError(try TeamViewsPackage.export(document, viewIDs: BuiltinViews.orderedIDs)) {
            XCTAssertEqual($0 as? TeamPackageError, .nothingToExport)
        }
        document.views.append(searchView(id: "shared"))
        XCTAssertThrowsError(try TeamViewsPackage.export(document, viewIDs: [])) {
            XCTAssertEqual($0 as? TeamPackageError, .nothingToExport)
        }
    }

    // MARK: - Preview

    func testPreviewClassifiesAddedOverwrittenAndSkippedWithoutWriting() throws {
        let target = store()
        try target.mutate { document in
            document.views.append(searchView(id: "personal", name: "我的"))
            document.views.append(searchView(id: "team", name: "旧团队版", scope: .teamImported))
        }
        let before = try String(contentsOf: target.fileURL, encoding: .utf8)

        let incoming = [
            searchView(id: "personal", name: "别人的"),
            searchView(id: "team", name: "新团队版", scope: .teamImported),
            searchView(id: "fresh", name: "新增")
        ]
        let preview = try TeamViewsPackage.preview(
            packageData(incoming),
            into: target.load().document,
            baseRevision: target.revision()
        )

        XCTAssertEqual(preview.added, ["fresh"])
        XCTAssertEqual(preview.overwritten, ["team"])
        XCTAssertEqual(preview.skipped.map(\.viewID), ["personal"])
        XCTAssertEqual(preview.skipped.first?.reason, .personalConflict)
        XCTAssertFalse(preview.skipped.first?.message.isEmpty ?? true)

        let after = try String(contentsOf: target.fileURL, encoding: .utf8)
        XCTAssertEqual(before, after, "a preview must not write anything")
    }

    func testOverwritingKeepsLocalPinAndHiddenAndTurnsRemindersOff() throws {
        let target = store()
        try target.mutate { document in
            document.views.append(searchView(id: "team", pinned: true, hidden: true, scope: .teamImported))
        }
        let incoming = [searchView(id: "team", name: "新团队版", pinned: false, hidden: false, scope: .teamImported)]
        let preview = try TeamViewsPackage.preview(
            packageData(incoming),
            into: target.load().document,
            baseRevision: target.revision()
        )
        try target.commit(preview)

        let reloaded = try XCTUnwrap(store().load().document.view(id: "team"))
        XCTAssertEqual(reloaded.name, "新团队版")
        XCTAssertEqual(reloaded.scope, .teamImported)
        XCTAssertTrue(reloaded.display.pinned, "local pin survives an update")
        XCTAssertTrue(reloaded.isHidden, "local visibility survives an update")
        XCTAssertEqual(reloaded.notifications.mode, .off)
        XCTAssertTrue(reloaded.notifications.triggers.isEmpty)
        XCTAssertEqual(reloaded.refreshPolicy, ViewRefreshPolicy())
    }

    func testImportedViewGetsTeamScopeAndDefaults() throws {
        let target = store()
        let incoming = [searchView(id: "fresh", pinned: true, hidden: true)]
        let preview = try TeamViewsPackage.preview(
            packageData(incoming),
            into: target.load().document,
            baseRevision: target.revision()
        )
        try target.commit(preview)

        let imported = try XCTUnwrap(store().load().document.view(id: "fresh"))
        XCTAssertEqual(imported.scope, .teamImported)
        XCTAssertFalse(imported.display.pinned)
        XCTAssertFalse(imported.isHidden)
        XCTAssertEqual(imported.notifications.mode, .off)
        XCTAssertEqual(imported.blockerRules.staleHours, 24, "shared rules travel with the view")
    }

    func testDetachedViewIsProtectedFromLaterImports() throws {
        let target = store()
        try target.mutate { document in
            document.views.append(searchView(id: "team", scope: .teamImported))
        }
        try target.detach(id: "team")
        XCTAssertEqual(store().load().document.view(id: "team")?.scope, .personal)

        let preview = try TeamViewsPackage.preview(
            packageData([searchView(id: "team", name: "上游新版")]),
            into: target.load().document,
            baseRevision: target.revision()
        )
        XCTAssertEqual(preview.skipped.map(\.reason), [.personalConflict])
        XCTAssertEqual(store().load().document.view(id: "team")?.name, "团队视图")
    }

    // MARK: - Rejected packages

    func testStorePreviewEntryReadsOnceAndCarriesTheRevision() throws {
        // D calls this single entry; there is no way to pair an old document with a new
        // revision from the call site.
        let target = store()
        try target.upsert(searchView(id: "existing"))
        let preview = try target.previewPackage(try packageData([searchView(id: "fresh")]))
        XCTAssertEqual(preview.baseRevision, target.revision())
        XCTAssertEqual(preview.added, ["fresh"])
        try target.commit(preview)
        XCTAssertNotNil(store().load().document.view(id: "fresh"))
    }

    func testNoOpWriteDoesNotMoveTheRevision() throws {
        let target = store()
        let view = searchView(id: "stable")
        try target.upsert(view)
        let revision = target.revision()
        try target.upsert(view) // identical content
        XCTAssertEqual(target.revision(), revision, "an unchanged write must not invalidate previews")
    }

    func testDuplicateIDsInsideAPackageRejectTheWholeFile() throws {
        let data = try packageData([searchView(id: "same"), searchView(id: "same")])
        XCTAssertThrowsError(try TeamViewsPackage.preview(data, into: store().load().document, baseRevision: 0)) { error in
            XCTAssertNotNil(error as? TeamPackageError)
        }
        XCTAssertNil(store().load().document.view(id: "same"))
    }

    func testUnsupportedPackageVersionIsRejected() throws {
        let data = try JSONEncoder().encode(Package(version: 2, views: [searchView(id: "future")]))
        XCTAssertThrowsError(try TeamViewsPackage.preview(data, into: store().load().document, baseRevision: 0)) {
            XCTAssertEqual($0 as? TeamPackageError, .unsupportedVersion(2))
        }
    }

    func testPackageWithOneInvalidViewIsRejectedWhole() throws {
        // Tolerance is for the user's own file, never for a package: a valid view must
        // not slip in next to a broken one.
        let target = store()
        try target.upsert(searchView(id: "existing", name: "Existing"))
        let before = try String(contentsOf: target.fileURL, encoding: .utf8)
        let data = Data("""
        {
          "version": 1,
          "views": [
            { "id": "good", "name": "Good", "kind": "search", "source": { "query": "is:pr" } },
            { "id": "bad", "kind": "search" }
          ]
        }
        """.utf8)

        XCTAssertThrowsError(try TeamViewsPackage.preview(data, into: target.load().document, baseRevision: target.revision())) { error in
            guard case .invalidPackage = error as? TeamPackageError else {
                return XCTFail("expected invalidPackage, got \(error)")
            }
        }
        XCTAssertNil(store().load().document.view(id: "good"))
        XCTAssertEqual(try String(contentsOf: target.fileURL, encoding: .utf8), before, "a rejected package writes nothing")
    }

    func testPackageWithoutViewsKeyIsRejected() throws {
        let data = Data(#"{"version": 1}"#.utf8)
        XCTAssertThrowsError(try TeamViewsPackage.preview(data, into: store().load().document, baseRevision: 0)) {
            guard case .invalidPackage = $0 as? TeamPackageError else {
                return XCTFail("expected invalidPackage, got \($0)")
            }
        }
    }

    func testPackageWithAnUnknownEnumValueIsRejected() throws {
        let data = Data("""
        {
          "version": 1,
          "views": [
            { "id": "future", "name": "Future", "kind": "search",
              "source": { "query": "is:pr" },
              "display": { "groupBy": "by_vibes" } }
          ]
        }
        """.utf8)
        XCTAssertThrowsError(try TeamViewsPackage.preview(data, into: store().load().document, baseRevision: 0)) {
            guard case .invalidPackage = $0 as? TeamPackageError else {
                return XCTFail("expected invalidPackage, got \($0)")
            }
        }
    }

    func testSearchViewWithoutQueryIsRejectedInAPackage() throws {
        try assertPackageRejectedForOneBadView(#"{ "id": "bad", "name": "Bad", "kind": "search" }"#)
    }

    func testMilestoneViewWithoutBindingIsRejectedInAPackage() throws {
        try assertPackageRejectedForOneBadView(#"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": {} }"#)
    }

    func testMilestoneViewWithUnusableBindingIsRejectedInAPackage() throws {
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg", "title": "3.10" } } }"#
        )
    }

    func testSourceOfTheWrongTypeIsRejectedInAPackage() throws {
        try assertPackageRejectedForOneBadView(#"{ "id": "bad", "name": "Bad", "kind": "search", "source": "is:pr" }"#)
    }

    func testRejectionCarriesAStructuredViolation() throws {
        let data = Data("""
        { "version": 1, "views": [
            { "id": "good", "name": "Good", "kind": "search", "source": { "query": "is:pr" } },
            { "id": "bad", "name": "Bad", "kind": "search", "source": {} }
        ] }
        """.utf8)
        XCTAssertThrowsError(try store().previewPackage(data)) { error in
            guard case .invalidPackage(let decodeError)? = error as? TeamPackageError,
                  case .invalidView(let position, let violation) = decodeError else {
                return XCTFail("expected a structured invalidView, got \(error)")
            }
            XCTAssertEqual(position, 1)
            XCTAssertEqual(violation, .missingSourceQuery)
            XCTAssertEqual(violation.code, "missing_source_query")
        }
    }

    func testWronglyTypedKnownFieldsAreRejectedInAPackage() throws {
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "search", "source": { "query": "is:pr" }, "icon": 42 }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "search", "source": { "query": "is:pr" }, "blockerRules": { "staleHours": "old" } }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "number": "7" } } }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "includeMerged": "yes" } } }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "additionalQuery": 5 } } }"#
        )
    }

    func testPinFlagAndNameLengthAreCheckedWithTheirOwnCodes() throws {
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "search", "source": { "query": "is:pr" }, "display": { "pinToMenuBar": "yes" } }"#
        )

        let longName = String(repeating: "a", count: 200)
        let data = Data("""
        { "version": 1, "views": [
            { "id": "good", "name": "Good", "kind": "search", "source": { "query": "is:pr" } },
            { "id": "bad", "name": "\(longName)", "kind": "search", "source": { "query": "is:pr" } }
        ] }
        """.utf8)
        XCTAssertThrowsError(try store().previewPackage(data)) { error in
            guard case .invalidPackage(let decodeError)? = error as? TeamPackageError,
                  case .invalidView(let position, let violation) = decodeError else {
                return XCTFail("expected a structured invalidView, got \(error)")
            }
            XCTAssertEqual(position, 1)
            XCTAssertEqual(violation, .nameTooLong(200), "a long name is not an empty name")
            XCTAssertEqual(violation.code, "name_too_long")
        }
    }

    func testBooleansAndIntegersAreNotInterchangeable() throws {
        // Parsed from JSON text on purpose: a hand-built [String: Any] does not reproduce
        // the NSNumber bridging this rejects.
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "number": true } } }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "includeMerged": 1 } } }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "search", "source": { "query": "is:pr" }, "display": { "pinToMenuBar": 1 } }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "search", "source": { "query": "is:pr" }, "isHidden": 1 }"#
        )
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "search", "source": { "query": "is:pr" }, "refreshPolicy": { "intervalSeconds": true } }"#
        )

        let versionData = Data(#"{ "version": true, "views": [] }"#.utf8)
        XCTAssertThrowsError(try store().previewPackage(versionData)) { error in
            guard case .invalidPackage(let decodeError)? = error as? TeamPackageError else {
                return XCTFail("expected invalidPackage, got \(error)")
            }
            XCTAssertEqual(decodeError, .invalidVersion, "true is not a version number")
        }
    }

    func testMilestoneNumberIsCheckedAtTheIntegerBoundaries() throws {
        // Int.max is a valid integer, one past it is not: the value must not wrap to Int.min.
        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "number": 9223372036854775808 } } }"#,
            violation: .wrongType(field: "source.milestone.number")
        )

        try assertPackageRejectedForOneBadView(
            #"{ "id": "bad", "name": "Bad", "kind": "milestone", "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "number": -9223372036854775809 } } }"#,
            violation: .wrongType(field: "source.milestone.number")
        )

        let data = Data("""
        { "version": 1, "views": [
            { "id": "big", "name": "Big", "kind": "milestone",
              "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "number": 9223372036854775807 } } }
        ] }
        """.utf8)
        let target = store()
        _ = try target.commit(try target.previewPackage(data))
        XCTAssertEqual(try target.load().document.view(id: "big")?.source.milestone?.number, Int.max)
    }

    func testValidNumbersAndBooleansStillImport() throws {
        let target = store()
        let data = Data("""
        { "version": 1, "views": [
            { "id": "sled", "name": "Sled", "kind": "milestone",
              "source": { "milestone": { "repo": "sampleorg/sampleorg", "title": "3.10", "number": 7, "includeMerged": false } },
              "display": { "pinToMenuBar": true },
              "refreshPolicy": { "intervalSeconds": 600, "maxItems": 120 },
              "isHidden": true }
        ] }
        """.utf8)

        let preview = try target.previewPackage(data)
        _ = try target.commit(preview)

        let view = try XCTUnwrap(target.load().document.view(id: "sled"))
        XCTAssertEqual(view.source.milestone?.number, 7)
        XCTAssertEqual(view.source.milestone?.includeMerged, false)
        // A package never carries local display state, so a well-typed pin flag is read
        // and then dropped by the import whitelist rather than applied.
        XCTAssertFalse(view.display.pinned)
        // Refresh settings and reminders are local, so the import replaces them with the
        // defaults; the well-typed numbers above only have to decode.
        XCTAssertEqual(view.refreshPolicy, ViewRefreshPolicy(), "the package's 600/120 must not survive")
        XCTAssertEqual(view.refreshPolicy.intervalSeconds, 300)
        XCTAssertEqual(view.refreshPolicy.maxItems, 50)
        XCTAssertFalse(view.isHidden)
    }

    private func assertPackageRejectedForOneBadView(
        _ badView: String,
        violation expected: SavedViewsViewViolation? = nil
    ) throws {
        let target = store()
        try target.upsert(searchView(id: "existing", name: "Existing"))
        let before = try String(contentsOf: target.fileURL, encoding: .utf8)
        let data = Data("""
        {
          "version": 1,
          "views": [
            { "id": "good", "name": "Good", "kind": "search", "source": { "query": "is:pr" } },
            \(badView)
          ]
        }
        """.utf8)

        XCTAssertThrowsError(try target.previewPackage(data)) { error in
            guard case .invalidPackage(let decodeError)? = error as? TeamPackageError else {
                return XCTFail("expected invalidPackage, got \(error)")
            }
            if let expected {
                XCTAssertEqual(decodeError, .invalidView(position: 1, violation: expected))
            }
        }
        XCTAssertNil(store().load().document.view(id: "good"))
        XCTAssertEqual(try String(contentsOf: target.fileURL, encoding: .utf8), before)
    }

    func testStructurallyBrokenPackageIsRejectedAndLeavesTheFileAlone() throws {
        let target = store()
        try target.mutate { document in document.views.append(searchView(id: "keep")) }
        let before = try String(contentsOf: target.fileURL, encoding: .utf8)

        XCTAssertThrowsError(try TeamViewsPackage.preview(Data("not json".utf8), into: target.load().document, baseRevision: target.revision()))
        XCTAssertThrowsError(try TeamViewsPackage.preview(Data(#"{"views": []}"#.utf8), into: target.load().document, baseRevision: target.revision()))
        XCTAssertEqual(try String(contentsOf: target.fileURL, encoding: .utf8), before)
    }

    // MARK: - Commit safety

    func testCommitRefusesAPreviewMadeAgainstAnOlderFile() throws {
        let target = store()
        let preview = try TeamViewsPackage.preview(
            packageData([searchView(id: "fresh")]),
            into: target.load().document,
            baseRevision: target.revision()
        )

        // Someone edits the file between preview and commit.
        try target.mutate { document in
            document.views.append(searchView(id: "concurrent", name: "并发编辑"))
        }
        XCTAssertThrowsError(try target.commit(preview)) {
            XCTAssertEqual($0 as? SavedViewsStoreError, .previewIsStale)
        }
        let reloaded = store().load().document
        XCTAssertNotNil(reloaded.view(id: "concurrent"), "the newer local edit must survive")
        XCTAssertNil(reloaded.view(id: "fresh"), "the stale preview must not be applied")
    }

    func testCommittedPreviewPersistsThroughARestart() throws {
        var document = store().load().document
        document.views.append(searchView(id: "shared", scope: .teamImported))
        let data = try TeamViewsPackage.export(document, viewIDs: ["shared"])

        let target = store()
        let preview = try TeamViewsPackage.preview(data, into: target.load().document, baseRevision: target.revision())
        XCTAssertEqual(preview.result.added, ["shared"])
        try target.commit(preview)

        let reloaded = store().load().document
        let imported = try XCTUnwrap(reloaded.view(id: "shared"))
        XCTAssertEqual(imported.scope, .teamImported)
        XCTAssertEqual(imported.source.query, "org:SampleOrg is:pr is:open")
        XCTAssertEqual(imported.display.groupBy, .repo)
        XCTAssertEqual(imported.display.sortBy, .createdAsc)
        XCTAssertEqual(imported.blockerRules.staleHours, 24)
        XCTAssertEqual(reloaded.views.prefix(BuiltinViews.orderedIDs.count).map(\.id), BuiltinViews.orderedIDs,
                       "the built-ins keep their canonical order after a team import")
    }
}
