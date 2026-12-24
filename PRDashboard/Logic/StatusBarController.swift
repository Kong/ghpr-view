import Cocoa
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private var statusBar: NSStatusBar
    private var statusItem: NSStatusItem
    private var popover: NSPopover
    private let onWillShow: () -> Void
    private let onWillClose: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onMarkAllAsRead: () -> Void
    private let onOpenCommandPalette: () -> Void
    private let defaultPopoverBehavior: NSPopover.Behavior
    private var latestPRList: PRList = .empty
    /// The profile list the status-item right-click splices in at its top. `nil` — or a provider
    /// that returns `nil` — keeps the menu exactly as it was before profiles existed, which is what
    /// one profile should look like.
    var profileSectionProvider: (() -> ProfileMenuContent?)?
    /// The profile items' action targets. `NSMenuItem.target` is weak and the menu is rebuilt on
    /// every right-click, so the previous targets stay here until the next menu replaces them.
    private var retainedProfileTargets: [AnyObject] = []

    private var eventMonitor: Any?
    private var hoverDetailVisibilityObserver: NSObjectProtocol?
    private var isHoverDetailPanelVisible = false
    private(set) var openingFromKeyboard = false
    private var previousApplication: NSRunningApplication?
    private weak var previousWindow: NSWindow?
    private weak var previousResponder: NSResponder?
    private var shouldRestoreFocus = false

    init(
        popover: NSPopover,
        onWillShow: @escaping () -> Void,
        onWillClose: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onMarkAllAsRead: @escaping () -> Void,
        onOpenCommandPalette: @escaping () -> Void = {}
    ) {
        self.statusBar = NSStatusBar.system
        self.statusItem = statusBar.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = popover
        self.onWillShow = onWillShow
        self.onWillClose = onWillClose
        self.onCheckForUpdates = onCheckForUpdates
        self.onMarkAllAsRead = onMarkAllAsRead
        self.onOpenCommandPalette = onOpenCommandPalette
        self.defaultPopoverBehavior = popover.behavior

        super.init()

        setupStatusBarButton()
        popover.delegate = self
        setupEventMonitor()
        observeHoverDetailVisibility()
    }

    deinit {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let hoverDetailVisibilityObserver {
            NotificationCenter.default.removeObserver(hoverDetailVisibilityObserver)
        }
    }

    private func setupStatusBarButton() {
        guard let button = statusItem.button else { return }

        // Use SF Symbol for menu bar icon (GitHub-like icon)
        if let image = NSImage(
            systemSymbolName: "arrow.triangle.pull",
            accessibilityDescription: String(localized: "Pull Requests")
        ) {
            image.isTemplate = true
            button.image = image
        } else {
            // Fallback to text if SF Symbol not available
            button.title = "PR"
        }

        button.action = #selector(handleClick(_:))
        button.target = self
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    /// Built on demand for the status-item right-click. Internal so tests can assert
    /// item titles and enablement without a live NSStatusBar.
    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        // NSMenu re-evaluates item enablement at display time; left on, it would
        // override the explicit state set on the mark-all item below.
        menu.autoenablesItems = false

        // The profile list sits at the very top: switching is the one thing people reach for in a
        // menu about many profiles, and a flat list is one aim away.
        if let section = profileSectionProvider?() {
            retainedProfileTargets = section.retained
            for item in section.items {
                menu.addItem(item)
            }
            menu.addItem(NSMenuItem.separator())
        }

        // Version info
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let gitVersion = GitVersion.displayString
        let versionItem = NSMenuItem(
            title: String(localized: "PR Dashboard v\(version) (\(build)) \(gitVersion)"),
            action: nil,
            keyEquivalent: ""
        )
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        menu.addItem(NSMenuItem.separator())

        let updateItem = NSMenuItem(
            title: String(localized: "Check for Updates…"),
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        let commandPaletteItem = NSMenuItem(
            title: String(localized: "Command Palette…"),
            action: #selector(openCommandPalette),
            keyEquivalent: ""
        )
        commandPaletteItem.target = self
        menu.addItem(commandPaletteItem)

        menu.addItem(NSMenuItem.separator())

        let markAllItem = NSMenuItem(
            title: String(localized: "Mark All PR Comments as Read"),
            action: #selector(markAllAsRead),
            keyEquivalent: ""
        )
        markAllItem.target = self
        markAllItem.isEnabled = latestPRList.authoredUnreadUnresolvedCount > 0
        menu.addItem(markAllItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: String(localized: "Quit PR Dashboard"),
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
        return menu
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func openCommandPalette() {
        closeMenu()
        onOpenCommandPalette()
    }

    @objc private func checkForUpdates() {
        onCheckForUpdates()
    }

    @objc private func markAllAsRead() {
        onMarkAllAsRead()
    }

    @objc private func handleClick(_ sender: AnyObject) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            statusItem.menu = makeContextMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover(sender)
        }
    }

    /// Ends the status-item menu if it is still tracking. A menu command that opens a window calls
    /// this so the panel is not opened behind a menu that is closing.
    func closeMenu() {
        statusItem.menu?.cancelTracking()
        statusItem.menu = nil
    }

    private func setupEventMonitor() {
        // Close popover when clicking outside
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown, !MenuTracker.shared.isTracking else { return }
            let window = self.popover.contentViewController?.view.window
            guard window?.attachedSheet == nil,
                  (window?.firstResponder as? NSTextView)?.hasMarkedText() != true,
                  window?.childWindows?.contains(where: { $0.isVisible }) != true else { return }
            self.hidePopover(self, restoringFocus: false)
        }
    }

    private func observeHoverDetailVisibility() {
        hoverDetailVisibilityObserver = NotificationCenter.default.addObserver(
            forName: .prHoverDetailPanelVisibilityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isVisible = notification.userInfo?[PRHoverDetailPanelVisibilityKey.isVisible] as? Bool == true
            // Delivered on the main queue before a focused Details panel becomes key.
            MainActor.assumeIsolated {
                self?.isHoverDetailPanelVisible = isVisible
                self?.updatePopoverBehaviorForHoverDetail()
            }
        }
    }

    private func updatePopoverBehaviorForHoverDetail() {
        let behavior: NSPopover.Behavior = isHoverDetailPanelVisible ? .semitransient : defaultPopoverBehavior
        if popover.behavior != behavior {
            popover.behavior = behavior
        }
    }

    /// Keep the context menu's mark-as-read state independent of the Saved Views count.
    func updateListContext(_ prList: PRList) {
        latestPRList = prList
    }

    func updateSavedViewsBadge(count: Int?) {
        let description = count.map { String(localized: "Saved Views count: \($0)") }
            ?? String(localized: "Saved Views count unavailable")
        updateBadge(count: count, accessibilityValue: description)
    }

    private func updateBadge(count: Int?, accessibilityValue: String) {
        guard let button = statusItem.button else { return }
        button.setAccessibilityLabel(String(localized: "Pull Requests"))
        button.setAccessibilityValue(accessibilityValue)
        if let image = NSImage(systemSymbolName: "arrow.triangle.pull", accessibilityDescription: nil) {
            image.isTemplate = true
            button.image = image
        }
        // A completed empty aggregation and an unavailable one both show just the icon.
        // The accessibility value distinguishes them rather than stating a fabricated zero.
        if let count, count > 0 {
            button.title = " \(badgeCountText(count))"
        } else {
            button.title = ""
        }
    }

    @objc func togglePopover(_ sender: AnyObject) {
        if popover.isShown {
            hidePopover(sender, restoringFocus: true)
        } else {
            showPopover(sender)
        }
    }

    func showPopover(_ sender: AnyObject) {
        guard let button = statusItem.button else { return }
        let event = NSApp.currentEvent
        openingFromKeyboard = event == nil || event?.type == .keyDown
        previousApplication = NSWorkspace.shared.frontmostApplication
        previousWindow = NSApp.keyWindow
        previousResponder = previousWindow?.firstResponder
        shouldRestoreFocus = false

        button.highlight(true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }

    func hidePopover(_ sender: AnyObject, restoringFocus: Bool) {
        shouldRestoreFocus = restoringFocus
        popover.performClose(sender)
        statusItem.button?.highlight(false)
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        onWillShow()
        updatePopoverBehaviorForHoverDetail()
    }

    func popoverWillClose(_ notification: Notification) {
        onWillClose()
        PRRowView.closeDetails()
        isHoverDetailPanelVisible = false
        updatePopoverBehaviorForHoverDetail()
        statusItem.button?.highlight(false)
    }

    func popoverDidClose(_ notification: Notification) {
        defer {
            shouldRestoreFocus = false
            previousApplication = nil
            previousWindow = nil
            previousResponder = nil
        }
        guard shouldRestoreFocus else { return }
        if let application = previousApplication, !application.isTerminated,
           application.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            application.activate(options: [])
        } else if let window = previousWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            if let responder = previousResponder {
                window.makeFirstResponder(responder)
            }
        }
    }
}
