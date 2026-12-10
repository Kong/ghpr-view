import XCTest
@testable import PRDashboard

/// One view model, two readers. The cache is keyed by revision alone otherwise, and the second
/// reader would be handed the first one's projection — a bug that only appears when both surfaces
/// read at the same revision, which is exactly what a running app does.
final class PRPanelProjectionCacheTests: XCTestCase {
    private func make() -> PRPanelProjection {
        PRPanelProjection.make(
            prList: .empty,
            searchText: "",
            selections: [:],
            pinnedIdentifiers: [],
            configuration: Configuration.default,
            now: Date()
        )
    }

    /// Positive control: the same reader twice at one revision is served from the cache, so the
    /// "rebuilt" count below cannot be explained by the cache never working at all.
    func testTheSameModeIsServedOnce() {
        var cache = PRPanelProjectionCache()
        var builds = 0
        _ = cache.projection(revision: 7, mode: .legacy, now: Date()) { _ in
            builds += 1
            return make()
        }
        _ = cache.projection(revision: 7, mode: .legacy, now: Date()) { _ in
            builds += 1
            return make()
        }
        XCTAssertEqual(builds, 1, "One reader at one revision must not rebuild")
    }

    func testAlternatingModesAtOneRevisionEachGetTheirOwn() {
        var cache = PRPanelProjectionCache()
        var builds = 0
        _ = cache.projection(revision: 7, mode: .legacy, now: Date()) { _ in
            builds += 1
            return make()
        }
        _ = cache.projection(revision: 7, mode: .savedViews, now: Date()) { _ in
            builds += 1
            return make()
        }
        XCTAssertEqual(builds, 2, "The second reader must not receive the first reader's projection")
        _ = cache.projection(revision: 7, mode: .legacy, now: Date()) { _ in
            builds += 1
            return make()
        }
        XCTAssertEqual(builds, 2, "Returning to a mode that is already built must not rebuild")
    }
}
