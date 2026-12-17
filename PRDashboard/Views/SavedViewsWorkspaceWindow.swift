import AppKit
import SwiftUI

/// Opening the workspace window, in one place.
///
/// The app route and the UI-test host must not have two versions of "open the workspace": a fixture
/// that opened the window its own way would prove the fixture, not the app. Both call this.
@MainActor
enum SavedViewsWorkspaceWindow {
    static let accessibilityIdentifier = "saved-views-workspace-window"

    /// Shows the window, creating it on first use and retargeting it afterwards.
    ///
    /// The two ways to open it are the two shapes of `viewID`, so a target can never be passed and
    /// then ignored:
    /// - a **named** view (`viewID`) is an explicit request — a selection for the active profile, so
    ///   it is recorded and the window shows it;
    /// - a **plain** open (`nil`, e.g. menubar "Activity" or the digest) shows whatever the profile
    ///   was already on and records nothing, so it never writes over the profile's remembered choice.
    ///   The caller opens only when a view resolves (`workspaceSelection.viewID != nil`), preserving
    ///   "no view, no window".
    @discardableResult
    static func show(
        viewID: String?,
        model: SavedViewWorkspaceModel,
        actions: SavedViewsWorkspaceActions = SavedViewsWorkspaceActions(),
        reusing window: inout NSWindow?,
        delegate: NSWindowDelegate? = nil
    ) -> NSWindow {
        // A named view is a selection in the active profile: record it in the one place that owns
        // selection. A plain open reuses the resolved selection and leaves it untouched.
        if let viewID {
            model.selectWorkspace(viewID)
        }
        let content = NSHostingController(rootView: SavedViewWorkspaceView(model: model, actions: actions))

        if let existing = window {
            existing.contentViewController = content
        } else {
            let created = NSWindow(contentViewController: content)
            created.title = String(localized: "Saved Views")
            created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.setContentSize(NSSize(width: 980, height: 600))
            created.minSize = NSSize(width: 760, height: 420)
            created.center()
            created.isReleasedWhenClosed = false
            created.delegate = delegate
            created.setAccessibilityIdentifier(accessibilityIdentifier)
            window = created
        }

        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return window!
    }
}
