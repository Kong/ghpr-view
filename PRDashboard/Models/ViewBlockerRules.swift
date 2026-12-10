import Foundation

/// Per-view overrides of `BlockerRules`, as they appear in `views.json` and in a
/// team package. Every field stays optional on purpose: `nil` means "not configured",
/// which must survive a round trip distinct from an explicitly chosen default value.
struct ViewBlockerRules: Equatable, Codable, Sendable {
    var staleHours: Int?
    var unassignedReviewHours: Int?
    var treatDraftAsBlocked: Bool?
    var excludeWeekendsForStaleness: Bool?
    var ignoreBotOnlyThreads: Bool?
    var treatOptionalCIFailureAsBlocked: Bool?
    var allowReadyWithoutReview: Bool?

    init(
        staleHours: Int? = nil,
        unassignedReviewHours: Int? = nil,
        treatDraftAsBlocked: Bool? = nil,
        excludeWeekendsForStaleness: Bool? = nil,
        ignoreBotOnlyThreads: Bool? = nil,
        treatOptionalCIFailureAsBlocked: Bool? = nil,
        allowReadyWithoutReview: Bool? = nil
    ) {
        self.staleHours = staleHours
        self.unassignedReviewHours = unassignedReviewHours
        self.treatDraftAsBlocked = treatDraftAsBlocked
        self.excludeWeekendsForStaleness = excludeWeekendsForStaleness
        self.ignoreBotOnlyThreads = ignoreBotOnlyThreads
        self.treatOptionalCIFailureAsBlocked = treatOptionalCIFailureAsBlocked
        self.allowReadyWithoutReview = allowReadyWithoutReview
    }

    /// The single place where a view's rules become engine input. `nil` falls back to
    /// the documented default; an explicit value, even one that equals the default, wins.
    func resolved() -> BlockerRules {
        let defaults = BlockerRules()
        return BlockerRules(
            staleHours: staleHours ?? defaults.staleHours,
            unassignedReviewHours: unassignedReviewHours ?? defaults.unassignedReviewHours,
            treatDraftAsBlocked: treatDraftAsBlocked ?? defaults.treatDraftAsBlocked,
            excludeWeekendsForStaleness: excludeWeekendsForStaleness ?? defaults.excludeWeekendsForStaleness,
            ignoreBotOnlyThreads: ignoreBotOnlyThreads ?? defaults.ignoreBotOnlyThreads,
            treatOptionalCIFailureAsBlocked: treatOptionalCIFailureAsBlocked ?? defaults.treatOptionalCIFailureAsBlocked,
            allowReadyWithoutReview: allowReadyWithoutReview ?? defaults.allowReadyWithoutReview
        )
    }

    var isEmpty: Bool {
        staleHours == nil && unassignedReviewHours == nil && treatDraftAsBlocked == nil
            && excludeWeekendsForStaleness == nil && ignoreBotOnlyThreads == nil
            && treatOptionalCIFailureAsBlocked == nil && allowReadyWithoutReview == nil
    }
}
