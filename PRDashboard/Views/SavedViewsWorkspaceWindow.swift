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
    /// `persist` separates the two ways the window opens. An explicit request — a named view from the
    /// socket, a menu item that names a view — *is* a selection for the active profile, so it is
    /// recorded (`persist: true`). A plain open (menubar "Activity", the digest) shows whatever the
    /// profile was already on and **must not** overwrite that with its own target, so it passes
    /// `persist: false`; without this a plain open wrote the first offered view over the profile's
    /// remembered choice.
    @discardableResult
    static func show(
        viewID: String,
        model: SavedViewWorkspaceModel,
        reusing window: inout NSWindow?,
        delegate: NSWindowDelegate? = nil,
        persist: Bool = true
    ) -> NSWindow {
        // Opening the workspace on a *named* view is a selection in the active profile: record it in
        // the one place that owns selection, so the window, the panel and a later profile switch
        // agree. A plain open reuses the resolved selection instead and leaves it untouched.
        if persist {
            model.selectWorkspace(viewID)
        }
        let content = NSHostingController(rootView: SavedViewWorkspaceView(model: model))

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
