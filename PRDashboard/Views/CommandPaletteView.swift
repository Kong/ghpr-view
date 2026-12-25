import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Saved Views H · Command Palette
//
// One floating search field over the round already on screen. The view draws what the pure
// resolver returns; the controller only routes keys and hands the chosen action back to the app.

@MainActor
final class CommandPaletteModel: ObservableObject {
    @Published var query: String = "" {
        didSet { refresh() }
    }
    @Published private(set) var result: SavedViewPaletteResult = .hint
    @Published private(set) var selection: Int = 0
    /// The input `result` was computed from. A round or profile change can make it stale without
    /// touching the query, so activation re-resolves instead of acting on an old entry.
    private var resolvedInput: SavedViewPaletteInput?

    /// Supplier of the active profile's views and current round. Called per keystroke; it must be
    /// a local read, never a fetch.
    var inputProvider: () -> SavedViewPaletteInput = {
        SavedViewPaletteInput(views: [], evaluations: [:])
    }
    var onAction: (SavedViewPaletteAction) -> Void = { _ in }

    func refresh() {
        let input = inputProvider()
        resolvedInput = input
        result = SavedViewCommandPalette.resolve(query, input: input)
        selection = result.entries.isEmpty ? 0 : min(selection, result.entries.count - 1)
    }

    /// Re-resolve when the round moved under the open palette. Returns whether it changed.
    @discardableResult
    private func refreshIfInputChanged() -> Bool {
        guard inputProvider() != resolvedInput else { return false }
        refresh()
        return true
    }

    func reset() {
        if query.isEmpty {
            result = .hint
            selection = 0
        } else {
            query = ""
        }
    }

    func move(by delta: Int) {
        guard !result.entries.isEmpty else { return }
        let count = result.entries.count
        selection = ((selection + delta) % count + count) % count
    }

    func activateSelection() {
        guard result.entries.indices.contains(selection) else { return }
        activate(result.entries[selection])
    }

    /// The one entry point for Return and a click. The target the user saw is re-checked against
    /// the current input: if it still exists its action runs, and if the round replaced it the
    /// list refreshes and waits for a second, deliberate choice instead of opening a substitute.
    func activate(_ entry: SavedViewPaletteEntry?) {
        guard let entry else { return }
        refreshIfInputChanged()
        guard let fresh = result.entries.first(where: {
            $0.id == entry.id && $0.action == entry.action
        }) else { return }
        onAction(fresh.action)
    }
}

struct CommandPaletteView: View {
    @ObservedObject var model: CommandPaletteModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search views, milestones, or cached pull requests", text: Binding(
                    get: { model.query },
                    set: { newValue in
                        if model.query != newValue { model.query = newValue }
                    }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($fieldFocused)
                .accessibilityIdentifier("saved-view-palette-field")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if model.result.entries.isEmpty {
                Text(model.result.note ?? "")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                    .accessibilityIdentifier("saved-view-palette-note")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(model.result.entries.enumerated()), id: \.element.id) { index, entry in
                                entryRow(entry, index: index)
                                    .id(entry.id)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 6)
                    }
                    .onChange(of: model.selection) { newValue in
                        guard model.result.entries.indices.contains(newValue) else { return }
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(model.result.entries[newValue].id, anchor: .center)
                        }
                    }
                }
                if let note = model.result.note {
                    Divider()
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .accessibilityIdentifier("saved-view-palette-note")
                }
            }

            Divider()
            HStack(spacing: 12) {
                Text("↑↓ move")
                Text("⏎ open")
                Text("esc close")
                Spacer()
                Text("v view · ms milestone · @author ci:fail")
            }
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .frame(width: 580, height: 420)
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("saved-view-palette")
        .onAppear {
            fieldFocused = true
        }
    }

    private func entryRow(_ entry: SavedViewPaletteEntry, index: Int) -> some View {
        let selected = index == model.selection
        return Button {
            model.activate(entry)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                    Text(entry.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let detail = entry.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("saved-view-palette-row-\(index)")
    }
}

@MainActor
final class CommandPaletteWindowController: NSObject, NSWindowDelegate {
    static let accessibilityIdentifier = "saved-view-palette-window"

    let model = CommandPaletteModel()
    private var window: NSWindow?
    private var keyMonitor: Any?
    private let onHide: () -> Void

    init(onHide: @escaping () -> Void = {}) {
        self.onHide = onHide
        super.init()
    }

    var isVisible: Bool { window?.isVisible == true }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func show() {
        let window = ensureWindow()
        model.reset()
        model.refresh()
        position(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    func hide() {
        removeKeyMonitor()
        window?.orderOut(nil)
        onHide()
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let hosting = NSHostingController(rootView: CommandPaletteView(model: model))
        let created = NSWindow(contentViewController: hosting)
        created.title = String(localized: "Command Palette")
        created.styleMask = [.titled, .closable, .fullSizeContentView]
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isMovableByWindowBackground = true
        created.level = .floating
        created.isReleasedWhenClosed = false
        created.hidesOnDeactivate = false
        created.delegate = self
        created.setContentSize(NSSize(width: 580, height: 420))
        created.setAccessibilityIdentifier(Self.accessibilityIdentifier)
        window = created
        return created
    }

    private func position(_ window: NSWindow) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 140
        )
        window.setFrameOrigin(origin)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible, event.window === self.window else { return event }
            switch event.keyCode {
            case 53: // esc
                self.hide()
                return nil
            case 36, 76: // return / enter
                self.model.activateSelection()
                return nil
            case 125: // down
                self.model.move(by: 1)
                return nil
            case 126: // up
                self.model.move(by: -1)
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if isVisible { hide() }
    }
}

// MARK: - Global hotkey (⌘⇧G)

private var commandPaletteHotKeyActions: [UInt32: () -> Void] = [:]
private var nextCommandPaletteHotKeyID: UInt32 = 1

private let commandPaletteHotKeyHandler: EventHandlerUPP = { _, event, _ in
    var identifier = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &identifier
    )
    guard status == noErr, let action = commandPaletteHotKeyActions[identifier.id] else {
        return noErr
    }
    DispatchQueue.main.async(execute: action)
    return noErr
}

/// Registers ⌘⇧G with Carbon so the palette opens from any app without needing Accessibility
/// permission. Registration can fail if another app already owns the shortcut; the menu item
/// stays available in that case.
@MainActor
final class CommandPaletteHotKey {
    private let identifier: UInt32
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init(keyCode: UInt32 = UInt32(kVK_ANSI_G), modifiers: UInt32 = UInt32(cmdKey | shiftKey)) {
        identifier = nextCommandPaletteHotKeyID
        nextCommandPaletteHotKeyID &+= 1
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    private let keyCode: UInt32
    private let modifiers: UInt32

    @discardableResult
    func register(_ action: @escaping () -> Void) -> Bool {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        if handlerRef == nil {
            InstallEventHandler(
                GetApplicationEventTarget(),
                commandPaletteHotKeyHandler,
                1,
                &eventType,
                nil,
                &handlerRef
            )
        }
        commandPaletteHotKeyActions[identifier] = action
        let hotKeyID = EventHotKeyID(signature: OSType(0x47485052), id: identifier)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status != noErr {
            commandPaletteHotKeyActions.removeValue(forKey: identifier)
            hotKeyRef = nil
            return false
        }
        return true
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        commandPaletteHotKeyActions.removeValue(forKey: identifier)
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        commandPaletteHotKeyActions.removeValue(forKey: identifier)
    }
}
