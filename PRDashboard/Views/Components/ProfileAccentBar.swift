import AppKit
import QuartzCore
import SwiftUI

/// The panel's top bar: a 3pt strip of the active profile's accent.
///
/// It replaces the row of profile pills. The strip only identifies the profile by colour; resting
/// the pointer on it fades in the profile's name just below, and a right-click anywhere on the
/// strip or the header's empty space opens the one switch menu (⌘P opens the same menu from the
/// keyboard). With a single profile the bar is not drawn at all, so the panel looks exactly as it
/// did before profiles existed.
struct ProfileAccentBar: View {
    @ObservedObject var model: ProfilePillModel
    /// Opens Settings from the menu's `Manage Profiles…` entry. `nil` leaves that entry out.
    var onManageProfiles: (() -> Void)? = nil

    var body: some View {
        // With one profile nothing is drawn, but the header keeps its right-click: that is the only
        // way into `Manage Profiles…` from the panel until Settings has a Profiles page.
        if !model.profiles.isEmpty {
            ProfileAccentBarRepresentable(model: model, onManageProfiles: onManageProfiles)
                .frame(height: ProfileAccentBarView.hitHeight)
                .accessibilityIdentifier(model.showsSwitcher ? "profile-accent-bar" : "profile-accent-bar-hidden")
                .accessibilityLabel("Active profile: \(model.activeProfile?.name ?? "")")
        }
    }
}

private struct ProfileAccentBarRepresentable: NSViewRepresentable {
    let model: ProfilePillModel
    let onManageProfiles: (() -> Void)?

    func makeNSView(context: Context) -> ProfileAccentBarView {
        let view = ProfileAccentBarView()
        view.onOpenMenu = { [weak model] host, anchored in
            guard let model else { return }
            // ⌘P has no pointer of its own: anchor the menu just under the bar so it appears where
            // the profile hint is, not wherever the pointer happens to rest.
            let point = anchored
                ? NSPoint(x: 0, y: ProfileAccentBarView.visibleHeight)
                : nil
            ProfileSwitchMenu.popUp(
                model: model,
                in: host,
                at: point,
                onManageProfiles: onManageProfiles
            )
        }
        return view
    }

    func updateNSView(_ view: ProfileAccentBarView, context: Context) {
        view.showsBar = model.showsSwitcher
        // The strip is the profile list drawn sideways: one equal slice per profile in menu order,
        // and only the active profile's slice carries its colour.
        let items = model.switchItems
        view.segmentCount = items.count
        view.activeSegment = items.firstIndex(where: \.isActive) ?? 0
        view.segmentIDs = items.map(\.id)
        view.segmentNames = items.map(\.name)
        view.segmentMuted = model.switchMutedFlags
        view.segmentColors = model.switchColors
        view.activeProfileName = model.activeProfile?.name
        view.activeProfileIsMuted = model.activeProfileIsMuted
        view.onSelectSegment = { [weak model] profileID in
            model?.onSelect?(profileID)
        }
    }
}

/// The strip itself.
///
/// It is 3pt tall and inset half a point from the panel's top edge, so it sits inside the panel's
/// rounded corner instead of biting through the window's bright rim. Its right-click target is the
/// whole header row under it, which makes the gesture comfortable. Left clicks are claimed only in
/// the top hot zone, where they switch to the slice under the pointer; everything below still falls
/// through to the panel. Resting the pointer in that hot zone grows the strip to 6pt, shows the
/// other slices faintly and fades in a small caption naming the slice under the pointer.
final class ProfileAccentBarView: NSView {
    static let visibleHeight: CGFloat = 3
    /// How tall the strip grows while the pointer rests in the top hot zone. The extra height is
    /// drawn inside this view's 44pt band, so nothing below it moves.
    static let hoverHeight: CGFloat = 6
    /// The transparent target above the strip that starts the expansion and the caption: the top
    /// 12pt, inclusive. Tall enough to be easy to hit, short enough that left clicks below it still
    /// reach the panel.
    static let hoverZoneHeight: CGFloat = 12
    static let expansionDuration: TimeInterval = 0.15
    /// Faint fill for the slices of profiles that are not active, shown only while expanded.
    static let inactiveSegmentAlpha: CGFloat = 0.28
    /// The slice under the pointer lifts a little above the other resting slices.
    static let hoveredSegmentAlpha: CGFloat = 0.5
    static let activeSegmentAlpha: CGFloat = 0.85
    /// Kept off the panel's rim: half a point at the top, half a point at each side.
    static let topInset: CGFloat = 0.5
    static let sideInset: CGFloat = 0.5
    /// The strip plus the header row under it: right-clicking the title area's empty space opens the
    /// same menu as the strip. Left clicks always fall through, and so do right clicks that land on
    /// the search field, which keeps its own editing menu.
    static let hitHeight: CGFloat = 44
    /// The caption hangs this far below the strip.
    static let captionGap: CGFloat = 4

    private static let fadeInDuration: TimeInterval = 0.3
    private static let fadeOutDuration: TimeInterval = 0.1

    /// `false` with a single profile: the strip is not painted and the caption never appears, while
    /// the right-click target stays in place for `Manage Profiles…`.
    var showsBar: Bool = true {
        didSet {
            guard showsBar != oldValue else { return }
            needsDisplay = true
            if !showsBar {
                setExpanded(false, animated: false)
                hideCaption(immediately: true)
            }
        }
    }

    /// The profiles behind the slices, in menu order. They drive the per-slice colour, the caption
    /// that follows the pointer and the left-click switch.
    var segmentIDs: [String] = [] {
        didSet { needsDisplay = true }
    }
    var segmentNames: [String] = [] {
        didSet { updateCaptionTarget() }
    }
    var segmentMuted: [Bool] = [] {
        didSet { updateCaptionTarget() }
    }
    var segmentColors: [NSColor] = [.controlAccentColor] {
        didSet {
            needsDisplay = true
            hoverOverlay.colors = segmentColors
            updateCaptionTarget()
        }
    }
    /// The active profile's name and mute flag, used for the caption while the pointer is in the
    /// hot zone but not over a particular slice.
    var activeProfileName: String? {
        didSet { updateCaptionTarget() }
    }
    var activeProfileIsMuted: Bool = false {
        didSet { updateCaptionTarget() }
    }

    /// Called with the profile id behind a slice the user left-clicked. The active slice is a
    /// no-op, so a stray click on the bar never re-runs the switch.
    var onSelectSegment: ((String) -> Void)?

    /// How many equal slices the strip is divided into — one per profile, in switch-menu order.
    var segmentCount: Int = 1 {
        didSet {
            guard segmentCount != oldValue else { return }
            if segmentCount < 2 {
                hoveredSegment = nil
                setExpanded(false, animated: false)
            }
            hoverOverlay.segmentCount = segmentCount
            needsDisplay = true
            updateCaptionTarget()
        }
    }

    /// Which slice carries the active profile's colour. The other slices stay unpainted.
    var activeSegment: Int = 0 {
        didSet {
            guard activeSegment != oldValue else { return }
            hoverOverlay.activeSegment = activeSegment
            needsDisplay = true
            updateCaptionTarget()
        }
    }

    /// The slice a profile's colour is painted in, inside the strip's own inset area.
    ///
    /// `count` slices share the strip equally, so two profiles are two halves and three are three
    /// thirds; the returned rectangle is the one belonging to `index`.
    static func segmentRect(
        index: Int,
        count: Int,
        inBounds bounds: NSRect,
        height: CGFloat = ProfileAccentBarView.visibleHeight
    ) -> NSRect {
        let strip = NSRect(
            x: sideInset,
            y: topInset,
            width: max(0, bounds.width - sideInset * 2),
            height: height
        )
        guard count > 0, strip.width > 0 else { return .zero }
        let sliceWidth = sliceWidth(strip: strip, count: count)
        let clamped = min(max(index, 0), count - 1)
        return NSRect(
            x: strip.minX + sliceWidth * CGFloat(clamped),
            y: strip.minY,
            width: sliceWidth,
            height: strip.height
        )
    }

    private static func sliceWidth(strip: NSRect, count: Int) -> CGFloat {
        count > 0 ? strip.width / CGFloat(count) : 0
    }

    /// Which slice a point falls in, or `nil` outside the strip's own horizontal span. Used for the
    /// hover highlight and for deciding whether a left click has a profile to switch to.
    static func segmentIndex(at point: NSPoint, count: Int, inBounds bounds: NSRect) -> Int? {
        guard count > 0 else { return nil }
        let strip = NSRect(
            x: sideInset,
            y: topInset,
            width: max(0, bounds.width - sideInset * 2),
            height: hoverHeight
        )
        guard strip.width > 0, point.x >= strip.minX, point.x < strip.maxX else { return nil }
        return min(count - 1, Int((point.x - strip.minX) / sliceWidth(strip: strip, count: count)))
    }

    /// The top hot zone: expanding, the caption and the left-click switch all live here, while the
    /// header row and the search field below keep their own left clicks.
    static func isInHoverZone(_ point: NSPoint) -> Bool {
        point.y >= 0 && point.y <= hoverZoneHeight
    }

    /// Only a strip with a real choice expands; a single profile stays exactly the hidden bar it
    /// was before profiles existed.
    static func canExpand(showsBar: Bool, segmentCount: Int) -> Bool {
        showsBar && segmentCount >= 2
    }

    /// Whether this pointer event has to start or end an expansion. Moving between slices inside
    /// the same state must only repaint the highlight and retarget the caption.
    static func shouldChangeExpansion(isExpanded: Bool, expanded: Bool) -> Bool {
        isExpanded != expanded
    }

    /// The band whose right click opens the profile menu: the strip plus the header row.
    static func isInMenuZone(_ point: NSPoint) -> Bool {
        point.y >= 0 && point.y <= hitHeight
    }

    /// Which pointer button, if any, the bar claims at a point.
    enum PointerRole: Equatable {
        case switchProfile
        case openMenu
    }

    enum PointerButton: Equatable {
        case left
        case right
    }

    /// The one hit rule the view uses and the tests exercise.
    static func pointerRole(
        for button: PointerButton,
        at point: NSPoint,
        showsBar: Bool,
        segmentCount: Int,
        inBounds bounds: NSRect
    ) -> PointerRole? {
        switch button {
        case .left:
            guard showsBar,
                  isInHoverZone(point),
                  segmentIndex(at: point, count: segmentCount, inBounds: bounds) != nil
            else { return nil }
            return .switchProfile
        case .right:
            return isInMenuZone(point) ? .openMenu : nil
        }
    }

    /// Whether a view under `point` is a text input, whose own right-click menu must survive.
    static func isOverTextInput(at point: NSPoint, hit: (NSPoint) -> NSView?) -> Bool {
        var view: NSView? = hit(point)
        while let current = view {
            if current is NSTextField || current is NSTextView { return true }
            view = current.superview
        }
        return false
    }

    /// The fill opacity of one slice in the expanded strip.
    static func segmentAlpha(index: Int, active: Int, hovered: Int?) -> CGFloat {
        if index == active { return activeSegmentAlpha }
        return index == hovered ? hoveredSegmentAlpha : inactiveSegmentAlpha
    }

    /// The profile a left click on `hoveredSegment` should switch to, or `nil` for the active slice
    /// (no-op) or a point that maps to no slice.
    static func switchTarget(
        hoveredSegment: Int?,
        activeSegment: Int,
        ids: [String]
    ) -> String? {
        guard let hoveredSegment,
              hoveredSegment != activeSegment,
              ids.indices.contains(hoveredSegment)
        else { return nil }
        return ids[hoveredSegment]
    }

    /// What the caption shows: the slice under the pointer, or the active profile when the pointer
    /// is in the hot zone but not over a slice.
    struct CaptionTarget: Equatable {
        let name: String?
        let isMuted: Bool
    }

    static func captionTarget(
        hoveredSegment: Int?,
        names: [String],
        muted: [Bool],
        activeName: String?,
        activeMuted: Bool
    ) -> CaptionTarget {
        if let hoveredSegment, names.indices.contains(hoveredSegment) {
            return CaptionTarget(
                name: names[hoveredSegment],
                isMuted: muted.indices.contains(hoveredSegment) ? muted[hoveredSegment] : false
            )
        }
        return CaptionTarget(name: activeName, isMuted: activeMuted)
    }

    /// Called with this view so the menu can anchor to it, and whether the menu should open at the
    /// panel's top rather than at the pointer.
    var onOpenMenu: ((NSView, Bool) -> Void)?

    private lazy var caption = ProfileNameCaption()
    private lazy var hoverOverlay = ExpandedBarOverlay()
    private var stripTrackingArea: NSTrackingArea?
    private var showWorkItem: DispatchWorkItem?
    private var keyMonitor: Any?
    private var dismissMonitor: Any?
    private var isExpanded = false
    private var hoveredSegment: Int? {
        didSet {
            guard hoveredSegment != oldValue else { return }
            hoverOverlay.hoveredSegment = hoveredSegment
            updateCaptionTarget()
        }
    }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeKeyMonitor()
        guard let window else { return }
        // AppKit only delivers `mouseMoved:` to a window that asked for it. Without this the strip
        // sees entry and exit but never movement, and a caption hidden by a click would not come
        // back until the pointer left the strip and returned.
        window.acceptsMouseMovedEvents = true
        // Any click or any key dismisses the caption before it does its own job; the event itself is
        // passed on untouched, so the search field, the toolbar and every shortcut keep working.
        dismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.hideCaption(immediately: true)
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.window === self.window,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "p"
            else { return event }
            // Any keyboard input dismisses the caption before the menu takes over.
            self.hideCaption(immediately: true)
            self.onOpenMenu?(self, true)
            return nil
        }
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let dismissMonitor {
            NSEvent.removeMonitor(dismissMonitor)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
        if let dismissMonitor {
            NSEvent.removeMonitor(dismissMonitor)
        }
        dismissMonitor = nil
    }

    // MARK: - Caption

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let stripTrackingArea {
            removeTrackingArea(stripTrackingArea)
        }
        let area = NSTrackingArea(
            rect: NSRect(x: 0, y: 0, width: bounds.width, height: Self.hoverZoneHeight),
            // Movement is tracked as well as entry: a click or a key hides the caption while the
            // pointer is still on the strip, and moving there again should bring it back without
            // having to leave the strip first.
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        stripTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard Self.canExpand(showsBar: showsBar, segmentCount: segmentCount) else { return }
        updateHover(for: event)
        setExpanded(true, animated: true)
        scheduleCaptionShow()
    }

    override func mouseMoved(with event: NSEvent) {
        guard Self.canExpand(showsBar: showsBar, segmentCount: segmentCount) else { return }
        updateHover(for: event)
        setExpanded(true, animated: true)
        scheduleCaptionShow()
    }

    override func mouseExited(with event: NSEvent) {
        hoveredSegment = nil
        setExpanded(false, animated: true)
        hideCaption()
    }

    /// Which slice the pointer is over, if any. Changing it repaints the expanded strip and retargets
    /// the caption so it names the profile under the pointer.
    private func updateHover(for event: NSEvent) {
        guard showsBar else {
            hoveredSegment = nil
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        hoveredSegment = Self.segmentIndex(at: point, count: segmentCount, inBounds: bounds)
    }

    private func setExpanded(_ expanded: Bool, animated: Bool) {
        guard Self.shouldChangeExpansion(isExpanded: isExpanded, expanded: expanded) else { return }
        isExpanded = expanded
        let targetHeight = expanded ? Self.hoverHeight : Self.visibleHeight
        let targetAlpha: CGFloat = expanded ? 1 : 0
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            hoverOverlay.alphaValue = targetAlpha
            hoverOverlay.frame = overlayFrame(height: targetHeight)
            layoutCaption()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.expansionDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            hoverOverlay.animator().frame = overlayFrame(height: targetHeight)
            hoverOverlay.animator().alphaValue = targetAlpha
            if caption.superview != nil {
                caption.animator().frame = captionFrame()
            }
        }
    }

    private func overlayFrame(height: CGFloat) -> NSRect {
        NSRect(
            x: Self.sideInset,
            y: Self.topInset,
            width: max(0, bounds.width - Self.sideInset * 2),
            height: height
        )
    }

    private func updateCaptionTarget() {
        let target = Self.captionTarget(
            hoveredSegment: hoveredSegment,
            names: segmentNames,
            muted: segmentMuted,
            activeName: activeProfileName,
            activeMuted: activeProfileIsMuted
        )
        caption.name = target.name
        caption.showsMutedBadge = target.isMuted
        if let hoveredSegment, segmentColors.indices.contains(hoveredSegment) {
            caption.dotColor = segmentColors[hoveredSegment]
        } else {
            caption.dotColor = segmentColors.indices.contains(activeSegment)
                ? segmentColors[activeSegment]
                : .controlAccentColor
        }
        layoutCaption()
    }

    /// The caption hangs `captionGap` below the strip, and follows it down while the strip is
    /// expanded. It is re-centred every time its text or mute badge changes width.
    private func layoutCaption() {
        guard caption.superview != nil else { return }
        caption.layoutSubtreeIfNeeded()
        caption.frame = captionFrame()
    }

    private func captionFrame() -> NSRect {
        let size = caption.fittingSize
        return NSRect(
            x: (bounds.width - size.width) / 2,
            y: Self.captionTop(expanded: isExpanded),
            width: size.width,
            height: size.height
        )
    }

    /// The caption's top edge: `captionGap` below the strip, at its resting or expanded height.
    static func captionTop(expanded: Bool) -> CGFloat {
        topInset + (expanded ? hoverHeight : visibleHeight) + captionGap
    }

    private func scheduleCaptionShow() {
        guard Self.canExpand(showsBar: showsBar, segmentCount: segmentCount), caption.name != nil else { return }
        switch Self.captionShowPlan(
            isHidden: caption.isHidden,
            alpha: caption.alphaValue,
            hasPendingShow: showWorkItem != nil
        ) {
        case .none, .visible:
            return
        case .restoreNow:
            // A fade-out is in flight. Waiting out the 300ms would let that 100ms fade finish and
            // hide the caption before the timer fired, so it comes straight back instead.
            setCaptionVisible(true)
        case .schedule:
            let work = DispatchWorkItem { [weak self] in
                self?.setCaptionVisible(true)
            }
            showWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.fadeInDuration, execute: work)
        }
    }

    /// What a pointer movement over the strip should do with the caption.
    enum CaptionShowPlan: Equatable {
        /// A show is already queued, or the caption is fully visible: nothing to do.
        case none
        case visible
        /// Partly faded out: restore it now rather than race the fade with a delayed show.
        case restoreNow
        /// Fully hidden: wait the hover delay before fading in.
        case schedule
    }

    static func captionShowPlan(
        isHidden: Bool,
        alpha: CGFloat,
        hasPendingShow: Bool
    ) -> CaptionShowPlan {
        if hasPendingShow { return .none }
        if !isHidden && alpha >= 0.99 { return .visible }
        if !isHidden && alpha > 0.001 { return .restoreNow }
        return .schedule
    }

    private func hideCaption(immediately: Bool = false) {
        showWorkItem?.cancel()
        showWorkItem = nil
        guard !caption.isHidden || caption.alphaValue != 0 else { return }
        if immediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            caption.alphaValue = 0
            caption.isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeOutDuration
            caption.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.caption.alphaValue == 0 else { return }
            self.caption.isHidden = true
        }
    }

    private func setCaptionVisible(_ visible: Bool) {
        showWorkItem = nil
        guard visible else {
            hideCaption()
            return
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            caption.alphaValue = 1
            caption.isHidden = false
            return
        }
        caption.isHidden = false
        // Re-showing during a fade-out retargets the same property, so the caption comes back
        // rather than completing the fade and vanishing again.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeInDuration
            caption.animator().alphaValue = 1
        }
    }

    // MARK: - Drawing

    override func layout() {
        super.layout()
        if hoverOverlay.superview == nil {
            addSubview(hoverOverlay)
            hoverOverlay.segmentCount = segmentCount
            hoverOverlay.activeSegment = activeSegment
            hoverOverlay.colors = segmentColors
        }
        hoverOverlay.frame = overlayFrame(height: isExpanded ? Self.hoverHeight : Self.visibleHeight)
        if caption.superview == nil {
            addSubview(caption)
        }
        layoutCaption()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showsBar else { return }
        let rect = Self.segmentRect(index: activeSegment, count: segmentCount, inBounds: bounds)
        guard rect.width > 0 else { return }
        let path = NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5)
        // Flat colour rather than a material: the strip must stay a quiet 3pt cue and not pick up
        // the glass the panel's own chrome uses.
        activeSegmentColor().withAlphaComponent(Self.activeSegmentAlpha).setFill()
        path.fill()
    }

    private func activeSegmentColor() -> NSColor {
        segmentColors.indices.contains(activeSegment)
            ? segmentColors[activeSegment]
            : .controlAccentColor
    }

    // MARK: - Click

    /// A left click inside the top hot zone switches to the slice under the pointer. Clicking the
    /// active slice does nothing, so the gesture cannot restart the profile it already shows.
    override func mouseDown(with event: NSEvent) {
        hideCaption(immediately: true)
        let point = convert(event.locationInWindow, from: nil)
        guard Self.pointerRole(
            for: .left,
            at: point,
            showsBar: showsBar,
            segmentCount: segmentCount,
            inBounds: bounds
        ) == .switchProfile else { return }
        let target = Self.switchTarget(
            hoveredSegment: Self.segmentIndex(at: point, count: segmentCount, inBounds: bounds),
            activeSegment: activeSegment,
            ids: segmentIDs
        )
        if let target {
            onSelectSegment?(target)
        }
    }

    // MARK: - Menu

    override func rightMouseDown(with event: NSEvent) {
        hideCaption(immediately: true)
        onOpenMenu?(self, false)
    }

    override func rightMouseUp(with event: NSEvent) {
        // The menu opens on the press; the release is consumed by the same gesture.
    }

    /// Right clicks belong to the whole 44pt header band; left clicks only to the top hot zone.
    /// Everything else — the search field, the toolbar — must keep receiving its own clicks, so the
    /// hit test declines them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        switch event.type {
        case .rightMouseDown, .rightMouseUp:
            guard super.hitTest(point) != nil,
                  Self.pointerRole(
                      for: .right,
                      at: local,
                      showsBar: showsBar,
                      segmentCount: segmentCount,
                      inBounds: bounds
                  ) == .openMenu
            else { return nil }
            return eventIsOverTextInput(event) ? nil : self
        case .leftMouseDown, .leftMouseUp:
            guard Self.pointerRole(
                for: .left,
                at: local,
                showsBar: showsBar,
                segmentCount: segmentCount,
                inBounds: bounds
            ) == .switchProfile
            else { return nil }
            return self
        default:
            return nil
        }
    }

    /// The hit test above claims every right click in the covered area before AppKit can hand it to
    /// the search field. Asking the window what is underneath — with this view out of the way —
    /// keeps the text field's own right-click menu, and the empty title area still opens ours.
    private func eventIsOverTextInput(_ event: NSEvent) -> Bool {
        guard let window, let content = window.contentView else { return false }
        isHidden = true
        defer { isHidden = false }
        // `hitTest` takes a point in the receiver's *superview* coordinates, and the receiver stays
        // the content view; only the point moves up a level. With no parent, the window's
        // coordinates already are the content view's.
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        return Self.isOverTextInput(at: point, hit: content.hitTest)
    }
}

/// The expanded strip. It lives in the bar's own 44pt band and only grows its frame downward, so
/// the toolbar and filter rail below never move. At rest it is fully transparent; while hovered it
/// fades in and reveals every slice faintly, with the pointer's slice a little brighter.
private final class ExpandedBarOverlay: NSView {
    var segmentCount: Int = 1 {
        didSet {
            guard segmentCount != oldValue else { return }
            needsDisplay = true
        }
    }

    var activeSegment: Int = 0 {
        didSet {
            guard activeSegment != oldValue else { return }
            needsDisplay = true
        }
    }

    var hoveredSegment: Int? {
        didSet {
            guard hoveredSegment != oldValue else { return }
            needsDisplay = true
        }
    }

    var colors: [NSColor] = [] {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    /// A hint layer only: clicks belong to the bar above it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard segmentCount > 0, bounds.width > 0, bounds.height > 0 else { return }
        let clip = NSBezierPath(roundedRect: bounds, xRadius: 1.5, yRadius: 1.5)
        clip.addClip()
        let sliceWidth = bounds.width / CGFloat(segmentCount)
        for index in 0..<segmentCount {
            let color = colors.indices.contains(index) ? colors[index] : .controlAccentColor
            let alpha = ProfileAccentBarView.segmentAlpha(
                index: index,
                active: activeSegment,
                hovered: hoveredSegment
            )
            // The active slice's top `visibleHeight` is already painted by the bar itself. Drawing
            // it again here would stack two 0.85 fills and darken the top half, so this layer only
            // contributes the extra height below it.
            let isActive = index == activeSegment
            let y = isActive ? ProfileAccentBarView.visibleHeight : 0
            let height = bounds.height - y
            guard height > 0 else { continue }
            color.withAlphaComponent(alpha).setFill()
            NSRect(
                x: sliceWidth * CGFloat(index),
                y: y,
                width: sliceWidth,
                height: height
            ).fill()
        }
    }
}

/// The name that fades in under the strip: a 6pt dot of the profile's accent, the name, and — for a
/// profile that silences notifications — a slashed bell.
final class ProfileNameCaption: NSView {
    private static let height: CGFloat = 18
    private static let horizontalPadding: CGFloat = 8
    private static let dotSize: CGFloat = 6
    private static let spacing: CGFloat = 4

    private let background = NSVisualEffectView()
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")
    private let bell = NSImageView()

    var dotColor: NSColor = .controlAccentColor {
        didSet { dot.layer?.backgroundColor = dotColor.cgColor }
    }

    var name: String? {
        didSet {
            label.stringValue = name ?? ""
            label.isHidden = (name ?? "").isEmpty
            invalidateIntrinsicContentSize()
        }
    }

    var showsMutedBadge: Bool = false {
        didSet {
            bell.isHidden = !showsMutedBadge
            invalidateIntrinsicContentSize()
        }
    }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true

        background.material = .toolTip
        background.blendingMode = .withinWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = Self.height / 2
        background.layer?.masksToBounds = true
        addSubview(background)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = Self.dotSize / 2
        dot.layer?.backgroundColor = dotColor.cgColor
        addSubview(dot)

        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.isHidden = true
        addSubview(label)

        bell.image = NSImage(systemSymbolName: "bell.slash.fill", accessibilityDescription: nil)
        bell.contentTintColor = .secondaryLabelColor
        bell.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        bell.isHidden = true
        addSubview(bell)

        alphaValue = 0
        isHidden = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Never part of the click geometry: the caption is a hint, not a control.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.horizontalPadding * 2 + measuredWidth(), height: Self.height)
    }

    private func measuredWidth() -> CGFloat {
        var width: CGFloat = Self.dotSize
        if !label.isHidden {
            width += Self.spacing + label.intrinsicContentSize.width
        }
        if !bell.isHidden {
            width += Self.spacing + 11
        }
        return width
    }

    override func layout() {
        super.layout()
        background.frame = bounds

        let midY = (bounds.height - Self.dotSize) / 2
        dot.frame = NSRect(x: Self.horizontalPadding, y: midY, width: Self.dotSize, height: Self.dotSize)

        var x = dot.frame.maxX
        if !label.isHidden {
            let size = label.intrinsicContentSize
            label.frame = NSRect(
                x: x + Self.spacing,
                y: (bounds.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
            x = label.frame.maxX
        }
        if !bell.isHidden {
            bell.frame = NSRect(x: x + Self.spacing, y: (bounds.height - 11) / 2, width: 11, height: 11)
        }
    }
}
