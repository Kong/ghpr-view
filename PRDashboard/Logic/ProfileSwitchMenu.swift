import AppKit

/// The one profile switch list.
///
/// The status item's right-click, the panel's top accent bar and ⌘P all show this same list, built
/// from the `ProfilePillModel` the switch itself reads: same profiles, same order, same active mark.
/// Choosing an item runs `model.onSelect`, which is still the compare-and-swap commit followed by
/// the activation entry — the menu never writes the store.
///
/// The list is flat everywhere. The status menu splices these items in at its own top, and the
/// panel's menu is nothing but these items, so there is no submenu to hover through on either side.
@MainActor
enum ProfileSwitchMenu {
    /// The items to show, plus the action targets that keep them alive. `nil` when there is no real
    /// choice (one profile, or none loaded) — the callers then draw exactly what they drew before
    /// profiles existed.
    static func makeContent(
        model: ProfilePillModel,
        onManageProfiles: (() -> Void)? = nil
    ) -> ProfileMenuContent? {
        // One profile has nothing to switch to, but the way into Settings must survive: the list is
        // then just the manage entry, and the bar itself stays hidden.
        guard model.showsSwitcher || onManageProfiles != nil else { return nil }

        let select = ProfileMenuCommand { [weak model] profileID in
            guard let profileID else { return }
            model?.onSelect?(profileID)
        }
        // `NSMenuItem.target` is weak; the caller keeps the commands alive for as long as the items
        // can be shown.
        var retained: [AnyObject] = [select]
        var items: [NSMenuItem] = []
        if model.showsSwitcher {
            items = model.switchItems.map { entry in
                let item = NSMenuItem(
                    title: entry.name,
                    action: #selector(ProfileMenuCommand.select(_:)),
                    keyEquivalent: ""
                )
                item.target = select
                item.representedObject = entry.id
                item.state = entry.isActive ? .on : .off
                item.toolTip = entry.name
                return item
            }
        }

        if let onManageProfiles {
            let manage = ProfileMenuCommand { _ in onManageProfiles() }
            retained.append(manage)
            if !items.isEmpty {
                items.append(.separator())
            }
            let item = NSMenuItem(
                title: String(localized: "Manage Profiles…"),
                action: #selector(ProfileMenuCommand.run(_:)),
                keyEquivalent: ""
            )
            item.target = manage
            items.append(item)
        }

        return ProfileMenuContent(items: items, retained: retained)
    }

    /// The panel's menu: the list on its own.
    static func makeMenu(
        model: ProfilePillModel,
        onManageProfiles: (() -> Void)? = nil
    ) -> NSMenu? {
        guard let content = makeContent(model: model, onManageProfiles: onManageProfiles) else {
            return nil
        }
        let menu = ProfileMenu()
        menu.retainedTargets = content.retained
        for item in content.items {
            menu.addItem(item)
        }
        return menu
    }

    /// Shows the panel's menu.
    ///
    /// A right-click opens it at the pointer. ⌘P has no pointer of its own, so it opens the menu
    /// anchored to the panel's top bar instead — the pointer can be anywhere on screen and the menu
    /// still appears where the profile hint lives.
    static func popUp(
        model: ProfilePillModel,
        in view: NSView?,
        at location: NSPoint? = nil,
        onManageProfiles: (() -> Void)? = nil
    ) {
        guard let menu = makeMenu(model: model, onManageProfiles: onManageProfiles) else { return }
        guard let host = view ?? NSApp.keyWindow?.contentView else { return }
        let point: NSPoint
        if let location {
            point = location
        } else {
            let windowPoint = host.window?.mouseLocationOutsideOfEventStream ?? .zero
            point = host.convert(windowPoint, from: nil)
        }
        menu.popUp(positioning: nil, at: point, in: host)
    }
}

/// The flat profile list, and the objects that must outlive it.
final class ProfileMenuContent {
    let items: [NSMenuItem]
    let retained: [AnyObject]

    init(items: [NSMenuItem], retained: [AnyObject]) {
        self.items = items
        self.retained = retained
    }
}

/// An `NSMenu` that owns its action targets, because `NSMenuItem.target` does not retain them.
private final class ProfileMenu: NSMenu {
    var retainedTargets: [AnyObject] = []

    init() {
        super.init(title: String(localized: "Switch Profile"))
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}

/// The one command class behind every item: a profile choice carries the id, `Manage Profiles…`
/// carries nothing.
private final class ProfileMenuCommand: NSObject {
    private let action: (String?) -> Void

    init(_ action: @escaping (String?) -> Void) {
        self.action = action
    }

    @objc func select(_ sender: NSMenuItem) {
        action(sender.representedObject as? String)
    }

    @objc func run(_ sender: NSMenuItem) {
        action(nil)
    }
}
