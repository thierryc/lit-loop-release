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
    private let acknowledgeFirstRun: () -> Bool
    private let openMainWindow: () -> Void
    private var pendingWelcome: Task<Void, Never>?
    private var menuOpen = false

    init(state: LoopState, navigation: WindowNavigation, defaults: UserDefaults = .standard,
         acknowledgeFirstRun: @escaping () -> Bool = { true },
         openMainWindow: @escaping () -> Void) {
        self.state = state
        self.navigation = navigation
        self.defaults = defaults
        self.acknowledgeFirstRun = acknowledgeFirstRun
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
        localModels.title = CodexIntegration.displayName
        localModels.target = self
        localModels.action = #selector(toggleLocalModels)
        menu.addItem(localModels)
        message.isEnabled = false
        menu.addItem(message)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Lit Loop"))
        menu.addItem(withTitle: "Open Lit Loop", action: #selector(openWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Models…", action: #selector(openModels), keyEquivalent: "").target = self
        let browse = menu.addItem(withTitle: "Browse models", action: #selector(openModelCatalog), keyEquivalent: "")
        browse.target = self
        browse.subtitle = "Full catalog on the web"
        browse.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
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
            guard acknowledgeFirstRun() else { return }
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
        navigation.section = .installedModels
        openWindow()
    }

    @objc private func openModelCatalog() {
        NSWorkspace.shared.open(CatalogModel.websiteURL)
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
    let title = NSTextField(labelWithString: CodexIntegration.displayName)
    private let detail = NSTextField(wrappingLabelWithString: CodexIntegration.integrationDescription)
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
        toggle.toolTip = detail.stringValue
        logo.image = NSImage(resource: .chatIntegrationLogo)
        logo.contentTintColor = .labelColor
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.setAccessibilityElement(false)
        let labels = NSStackView(views: [title, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        for control in [labels as NSView, toggle, logo] {
            control.translatesAutoresizingMaskIntoConstraints = false
            addSubview(control)
        }
        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            logo.widthAnchor.constraint(equalToConstant: 48),
            logo.heightAnchor.constraint(equalToConstant: 48),
            logo.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 2),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -8),
            detail.widthAnchor.constraint(equalTo: labels.widthAnchor),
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
