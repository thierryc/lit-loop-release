import AppKit
import Observation
import SwiftUI

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    static let greeting = "Hello, keep me in the Loop 😉"
    private static let welcomeKey = "menuBar.hasShownWelcome"

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let welcome = NSPopover()
    let menu = NSMenu(title: "Lit Loop")
    // The Wi-Fi status menu is approximately 308 points wide on a Retina display.
    private static let menuWidth: CGFloat = 308
    private let header = ModelSwitchRow()
    private let localModels = NSMenuItem()
    private let message = NSMenuItem()
    private let defaults: UserDefaults
    private let state: LoopState
    private let navigation: WindowNavigation
    private let openMainWindow: () -> Void
    private var pendingWelcome: Task<Void, Never>?
    private var menuOpen = false

    init(state: LoopState, navigation: WindowNavigation, defaults: UserDefaults = .standard,
         openMainWindow: @escaping () -> Void) {
        self.state = state
        self.navigation = navigation
        self.defaults = defaults
        self.openMainWindow = openMainWindow
        super.init()
        statusItem.autosaveName = "Lit Loop"
        statusItem.button?.image = NSImage(named: "LitLoopMenuMark")
        statusItem.button?.setAccessibilityLabel("Lit Loop")
        menu.autoenablesItems = false
        menu.delegate = self
        menu.minimumWidth = Self.menuWidth
        header.toggle.target = self
        header.toggle.action = #selector(toggleLocalModels)
        localModels.view = header
        localModels.title = "Codex"
        localModels.target = self
        localModels.action = #selector(toggleLocalModels)
        menu.addItem(localModels)
        message.isEnabled = false
        menu.addItem(message)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Lit Loop"))
        menu.addItem(withTitle: "Open Lit Loop", action: #selector(openWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Models…", action: #selector(openModels), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Lit Loop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        observePicker()
        statusItem.menu = menu
        welcome.behavior = .transient
    }

    private func observePicker() {
        withObservationTracking {
            localModels.state = state.linked ? .on : .off
            localModels.isEnabled = state.canChangeConnection && (state.linked || state.hasChatModels)
            header.toggle.state = localModels.state
            header.toggle.isEnabled = localModels.isEnabled
            header.toggle.toolTip = "Use local models in Codex"
            header.title.textColor = localModels.isEnabled ? .labelColor : .disabledControlTextColor
            let note = state.connectionActivity ?? ""
            if message.title != note {
                message.title = note
                let label = NSTextField(wrappingLabelWithString: note)
                label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                label.textColor = .secondaryLabelColor
                let width = Self.menuWidth - 40
                let height = ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10000)).height ?? label.intrinsicContentSize.height)
                label.frame = NSRect(x: 12, y: 4, width: width, height: height)
                let row = NSView(frame: NSRect(x: 0, y: 0, width: width + 24, height: height + 8))
                row.addSubview(label)
                message.view = row
            }
            message.isHidden = note.isEmpty
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePicker() }
        }
    }

    @objc private func toggleLocalModels() {
        guard localModels.isEnabled else { return }
        menu.cancelTracking()
        Task {
            await state.requestPickerChange(.connection(!state.linked))
            if state.notice != nil { openWindow() }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        pendingWelcome?.cancel()
        pendingWelcome = nil
        welcome.animates = false
        welcome.close()
        Task { await state.menuOpened() }
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
    }

    @objc private func openWindow() {
        NSApp.activate()
        openMainWindow()
    }

    @objc private func openModels() {
        navigation.section = .models
        openWindow()
    }

    @objc private func openSettings() {
        navigation.openSettings(in: openWindow)
    }

    func scheduleWelcome() {
        guard !defaults.bool(forKey: Self.welcomeKey), !menuOpen, pendingWelcome == nil else { return }
        pendingWelcome = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self else { return }
            pendingWelcome = nil
            guard !menuOpen, let button = statusItem.button, button.window?.isVisible == true else { return }
            let label = Text(verbatim: Self.greeting)
                .font(.system(size: 13))
                .fixedSize()
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            let controller = NSHostingController(rootView: label)
            controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            welcome.contentViewController = controller
            welcome.contentSize = controller.view.fittingSize
            welcome.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if welcome.isShown { defaults.set(true, forKey: Self.welcomeKey) }
        }
    }
}

@MainActor
private final class ModelSwitchRow: NSView {
    let toggle = NSSwitch()
    let title = NSTextField(labelWithString: "Codex")
    private let detail = NSTextField(labelWithString: "Use local models in Codex")
    private let logo = NSImageView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 284, height: 52))
        autoresizingMask = [.width]
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        toggle.setAccessibilityLabel(title.stringValue)
        title.setAccessibilityElement(false)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.setAccessibilityElement(false)
        toggle.setAccessibilityHelp(detail.stringValue)
        logo.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 23, weight: .regular))
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.setAccessibilityElement(false)
        for control in [title as NSView, toggle, logo, detail] {
            control.translatesAutoresizingMaskIntoConstraints = false
            addSubview(control)
        }
        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            logo.widthAnchor.constraint(equalToConstant: 28),
            logo.heightAnchor.constraint(equalToConstant: 28),
            logo.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 10),
            title.bottomAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -8),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === toggle || hit.isDescendant(of: toggle) ? hit : self
    }

    override func mouseUp(with event: NSEvent) {
        if toggle.isEnabled && bounds.contains(convert(event.locationInWindow, from: nil)) {
            toggle.performClick(nil)
        }
    }
}
