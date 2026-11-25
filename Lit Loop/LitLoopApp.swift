import AppKit
import Carbon
import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case apps = "Apps"
    case models = "Models"
    case settings = "Settings"

    static let preference = "navigation.section"
    var id: Self { self }

    var icon: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .models: "square.3.layers.3d"
        case .settings: "gearshape"
        }
    }
}

@MainActor
@Observable
final class WindowNavigation {
    private let defaults: UserDefaults
    var section: AppSection {
        didSet {
            if section != oldValue { defaults.set(section.rawValue, forKey: AppSection.preference) }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        section = defaults.string(forKey: AppSection.preference).flatMap(AppSection.init(rawValue:)) ?? .models
    }

    func openSettings(in showMainWindow: () -> Void) {
        section = .settings
        showMainWindow()
    }
}

@main
struct LitLoopApp: App {
    @NSApplicationDelegateAdaptor(LoopAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let _ = delegate.showMainWindow = { openWindow(id: "main") }
        Window("Lit Loop", id: "main") {
            Dashboard(state: delegate.state, navigation: delegate.navigation)
        }
        .defaultSize(width: 920, height: 630)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) { UpdateMenuButton() }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    delegate.navigation.openSettings {
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                }
                .keyboardShortcut(",")
            }
        }
    }
}

@MainActor
final class LoopAppDelegate: NSObject, NSApplicationDelegate {
    let state = LoopState()
    let navigation = WindowNavigation()
    var showMainWindow: (() -> Void)?
    private var menuBar: MenuBarController?
    private var isPreparing = false
    private var testHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !testHost else { return }
        Task { await AppUpdates.shared.start() }
        state.startCatalogMonitor()
        Task { await state.refreshModelLibrary() }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self, selector: #selector(volumeDidChange(_:)), name: event, object: nil)
        }
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let viaLogin = launchEvent?.eventID == AEEventID(kAEOpenApplication)
            && launchEvent?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        menuBar = MenuBarController(state: state, navigation: navigation) { [weak self] in
            self?.showMainWindow?()
        }
        if !viaLogin {
            showMainWindow?()
            menuBar?.scheduleWelcome()
        }
    }

    @objc private func volumeDidChange(_ notification: Notification) {
        Task { await state.refreshModelLibrary() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow?()
        menuBar?.scheduleWelcome()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !testHost else { return .terminateNow }
        guard !isPreparing else { return .terminateLater }
        isPreparing = true
        Task {
            let ready = await state.prepareToQuit()
            isPreparing = false
            sender.reply(toApplicationShouldTerminate: ready)
            if !ready {
                let alert = NSAlert()
                alert.messageText = "Lit Loop is still open"
                alert.informativeText = "Finish the current operation or turn off the Codex connection, then quit again."
                NSApp.activate()
                alert.runModal()
            }
        }
        return .terminateLater
    }
}
