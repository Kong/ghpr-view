import Foundation

/// How the Saved Views filter rail moves from one committed arrangement to the next.
///
/// Two changes look similar on screen but must not animate the same way. Switching to another
/// Profile can change how many cells the track holds (four slots ↔ the single fixed cell), so a
/// width interpolation would stretch the glass pill and flash its rounded corners. Switching filters
/// inside one Profile never changes the cells, only which one is selected, and that is the move the
/// approved 0.16s slide is for.
enum SavedViewsRailTransition: Equatable {
    /// Nothing to do: the first draw, or the same Profile redrawn.
    case none
    /// Another Profile: draw the two arrangements at their own sizes and cross-dissolve, with no
    /// frame interpolation between them.
    case crossDissolve
    /// Another Profile under Reduce Motion: draw the new layout straight away, because a fade is
    /// still motion a person asked to avoid.
    case instant
}

/// The one decision that separates a Profile switch from an in-Profile filter change.
///
/// The decision is keyed on the Profile **id** and nothing else. That is what makes the "both
/// Profiles happen to select `All`" case correct: the selection cannot be equal-but-switching,
/// because the selection is not an input at all. The rail's identity is the Profile id for the same
/// reason (`SavedViewsRailTrack`), so a selection change can never remount the view and a Profile
/// change always does.
enum SavedViewsRailTransitionPlanner {
    /// The cross-dissolve length. Long enough to read as a fade, short enough not to feel like a
    /// loading state.
    static let fadeDuration: TimeInterval = 0.18

    /// Decide how to move from `previousProfileID` to `currentProfileID`.
    ///
    /// - Parameters:
    ///   - previousProfileID: the Profile the rail is currently drawn for, `nil` before the first
    ///     draw.
    ///   - currentProfileID: the Profile that was just committed.
    ///   - reduceMotion: the system Reduce Motion setting.
    static func plan(
        fromProfileID previousProfileID: String?,
        toProfileID currentProfileID: String,
        reduceMotion: Bool
    ) -> SavedViewsRailTransition {
        // No earlier arrangement to move from: this is the first draw, not a transition.
        guard let previousProfileID else { return .none }
        // Same Profile: the cells may change selection, but the layout does not. The glass keeps its
        // own slide; remounting the rail here would interrupt it.
        guard previousProfileID != currentProfileID else { return .none }
        return reduceMotion ? .instant : .crossDissolve
    }
}
