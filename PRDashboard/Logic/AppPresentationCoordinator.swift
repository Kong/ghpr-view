import Foundation

/// What a window or the menu bar asks Settings to show for the active profile.
enum ProfileSettingsIntent: Equatable, Sendable {
    case manageProfiles
    case editTeam
    case editViews
    case applyRecommendedViews
}

/// The two sections of one profile in the consolidated Profiles settings page.
enum ProfileSettingsSection: Equatable, Sendable {
    case basicAndTeam
    case viewsAndMenuBar
}

/// A resolved request: the profile is the one active when the person clicked, never one that
/// happened to become active while Settings was opening.
struct ProfileSettingsRoute: Equatable, Sendable {
    let intent: ProfileSettingsIntent
    let profileID: String
    let section: ProfileSettingsSection
    let recommendedPreset: RecommendedViews.Preset?

    var legacyTab: SettingsTab {
        switch intent {
        case .editTeam:
            return .team
        case .manageProfiles, .editViews, .applyRecommendedViews:
            return section.legacyTab
        }
    }
}

struct ProfileSettingsRouteRequest: Equatable, Sendable {
    let route: ProfileSettingsRoute
    let serial: Int
}

enum ProfileSettingsRouting {
    /// Resolves an intent from one document snapshot. A missing captured profile ends the request
    /// rather than falling back to another profile.
    static func resolve(
        _ intent: ProfileSettingsIntent,
        in document: ProfilesDocument
    ) -> ProfileSettingsRoute? {
        guard let profile = document.profile(id: document.activeProfileID) else { return nil }
        switch intent {
        case .manageProfiles, .editTeam:
            return ProfileSettingsRoute(
                intent: intent,
                profileID: profile.id,
                section: .basicAndTeam,
                recommendedPreset: nil
            )
        case .editViews:
            return ProfileSettingsRoute(
                intent: intent,
                profileID: profile.id,
                section: .viewsAndMenuBar,
                recommendedPreset: nil
            )
        case .applyRecommendedViews:
            return ProfileSettingsRoute(
                intent: intent,
                profileID: profile.id,
                section: .viewsAndMenuBar,
                recommendedPreset: RecommendedViews.Context(kind: profile.kind).preset
            )
        }
    }

    static func legacyTab(for section: ProfileSettingsSection) -> SettingsTab {
        section.legacyTab
    }
}

enum AppPresentation: Identifiable {
    case settings(SettingsTab)
    case profileSettings(ProfileSettingsIntent)
    case jiraSetup(JiraSetupContext)
    /// A Saved Views workspace window, opened on one view.
    case workspace(String)

    var id: UUID {
        switch self {
        case .settings(_), .profileSettings(_):
            return UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        case .jiraSetup(let context):
            return context.id
        case .workspace(_):
            // There is one workspace window; opening another view retargets it rather than stacking
            // windows, so the identity is constant.
            return UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        }
    }
}

@MainActor
final class AppPresentationCoordinator {
    typealias PresentationHandler = (AppPresentation) -> Void

    private let presentationHandler: PresentationHandler

    init(presentationHandler: @escaping PresentationHandler) {
        self.presentationHandler = presentationHandler
    }

    func present(_ presentation: AppPresentation) {
        presentationHandler(presentation)
    }
}
