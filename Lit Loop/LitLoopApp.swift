import AppKit
import Carbon
import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case apps = "Apps"
    case installedModels = "Installed Models"
    case discover = "Discover"
    case settings = "Settings"
    case help = "Help"

    static let preference = "navigation.section"
    var id: Self { self }

    var icon: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .installedModels: "square.3.layers.3d"
        case .discover: "magnifyingglass"
        case .settings: "gearshape"
        case .help: "questionmark.circle"
        }
    }
}

@MainActor
@Observable
final class WindowNavigation {
    private let defaults: UserDefaults
    var recoveryGuide: URL?
    private(set) var downloadFocus: DownloadFocus?

    struct DownloadFocus: Equatable {
        let modelID: CatalogModel.ID
        private let requestID = UUID()
    }

    func showConnectionHelp() {
        recoveryGuide = Bundle.main.url(forResource: "codex-recovery", withExtension: "md")
    }

    var section: AppSection {
        didSet {
            guard section != oldValue else { return }
            if section != .discover { downloadFocus = nil }
            defaults.set(section.rawValue, forKey: AppSection.preference)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        section = defaults.string(forKey: AppSection.preference).flatMap(AppSection.init(rawValue:)) ?? .installedModels
    }

    func showDiscover(downloadID: CatalogModel.ID? = nil) {
        section = .discover
        downloadFocus = downloadID.map { DownloadFocus(modelID: $0) }
    }

    func openSettings(in showMainWindow: () -> Void) {
        section = .settings
        showMainWindow()
    }
}

@main
enum LitLoopEntry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        guard arguments.first == BackgroundPicker.launchArgument else {
            LitLoopApp.main()
            return
        }
        let support = arguments.dropFirst().first.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? LoopPaths.support
        Task.detached {
            do {
                try await BackgroundPicker.run(support: support)
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
        }
        dispatchMain()
    }
}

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
                    guard delegate.acknowledgeFirstRun() else { return }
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
    let state = LoopState(integration: .init(backgroundPickerService: .launchAgent))
    let navigation = WindowNavigation()
    var showMainWindow: (() -> Void)?
    private var menuBar: MenuBarController?
    private var isPreparing = false
    private let firstRunNotice = FirstRunNotice()
    private var pendingDownloadURLs: [URL] = []
    private var testHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !testHost else { return }
        state.startCatalogMonitor()
        Task { await state.refreshModelLibrary() }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self, selector: #selector(volumeDidChange(_:)), name: event, object: nil)
        }
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let viaLogin = launchEvent?.eventID == AEEventID(kAEOpenApplication)
            && launchEvent?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        menuBar = MenuBarController(state: state, navigation: navigation, acknowledgeFirstRun: { [weak self] in
            self?.acknowledgeFirstRun() == true
        }, openMainWindow: { [weak self] in
            guard let self, acknowledgeFirstRun() else { return }
            showMainWindow?()
        })
        if !viaLogin {
            guard acknowledgeFirstRun() else { return }
            showMainWindow?()
            menuBar?.scheduleWelcome()
        }
        AppUpdates.shared.start()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let downloads = urls.filter { $0.scheme == "litloop" }
        guard !downloads.isEmpty else { return }
        pendingDownloadURLs.append(contentsOf: downloads)
        guard acknowledgeFirstRun() else { return }
        showMainWindow?()
        application.activate()
    }

    func acknowledgeFirstRun() -> Bool {
        guard testHost || firstRunNotice.acknowledge(present: {
            NSApp.activate()
            if firstRunNotice.makeAlert().runModal() == .alertFirstButtonReturn { return true }
            pendingDownloadURLs.removeAll()
            Task { NSApp.terminate(nil) }
            return false
        }) else { return false }
        let downloads = pendingDownloadURLs
        pendingDownloadURLs.removeAll()
        for url in downloads {
            do {
                let model = try state.openCatalogDownload(url)
                navigation.showDiscover(downloadID: model.id)
            } catch {
                let focusedModel = CatalogModel.all.first { $0.id == state.downloadingID }
                navigation.showDiscover(downloadID: focusedModel?.id)
                state.notice = error.localizedDescription
            }
        }
        return true
    }

    @objc private func volumeDidChange(_ notification: Notification) {
        Task { await state.refreshModelLibrary() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard acknowledgeFirstRun() else { return false }
        showMainWindow?()
        menuBar?.scheduleWelcome()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !testHost else { return .terminateNow }
        guard !isPreparing else { return .terminateLater }
        isPreparing = true
        if state.hasCodexConnectionToRestore && !confirmQuit(sender) {
            isPreparing = false
            return .terminateCancel
        }
        Task {
            let ready = await state.prepareToQuit()
            let failure = ready ? nil : state.notice
            if !ready { state.notice = nil }
            isPreparing = false
            sender.reply(toApplicationShouldTerminate: ready)
            if !ready { showQuitFailure(failure, application: sender) }
        }
        return .terminateLater
    }

    static func quitConfirmationAlert(keepPicker: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = keepPicker ? "Quit Lit Loop?" : "Disconnect ChatGPT and quit Lit Loop?"
        if keepPicker {
            alert.informativeText = """
            ChatGPT will stay open and keep its model list. Work using local models may stop. Reopen Lit Loop to use those models again.
            """
        } else {
            alert.informativeText = """
            Lit Loop will restore your previous Codex settings and leave ChatGPT open. A task using a local model may stop.

            To use local models again, reopen Lit Loop, choose Apps → ChatGPT → Connect, then start a new Codex chat.
            """
        }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let quit = alert.addButton(withTitle: keepPicker ? "Quit Lit Loop" : "Disconnect and Quit")
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        return alert
    }

    private func confirmQuit(_ application: NSApplication) -> Bool {
        application.activate()
        return Self.quitConfirmationAlert(keepPicker: state.keepsCodexPickerOnQuit).runModal() == .alertSecondButtonReturn
    }

    private func showQuitFailure(_ detail: String?, application: NSApplication) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Lit Loop is still open"
        alert.informativeText = detail ?? "Finish the current operation and try quitting again."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Connection Help")
        application.activate()
        if alert.runModal() == .alertSecondButtonReturn {
            navigation.section = .apps
            showMainWindow?()
            navigation.showConnectionHelp()
        }
    }
}

@MainActor
final class FirstRunNotice: NSObject {
    private static let key = "onboarding.acknowledgedExperimentalUse"
    private let defaults: UserDefaults
    private var presenting = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func acknowledge(present: () -> Bool) -> Bool {
        if defaults.bool(forKey: Self.key) { return true }
        guard !presenting else { return false }
        presenting = true
        defer { presenting = false }
        guard present() else { return false }
        defaults.set(true, forKey: Self.key)
        return true
    }

    func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Before you use Lit Loop"
        alert.informativeText = """
        Lit Loop is experimental open-source software provided as is under the MIT License, without warranty. Bugs and incorrect model output are possible. Review results and tool actions before relying on them.

        The installer contains the app and its runtimes. Discover recommends third-party models. When you choose a download, Lit Loop retrieves the files from Hugging Face or uses your cache. Review each model’s license before downloading or importing it, and make sure it permits your intended use.

        Thank you to Hugging Face, the model authors, and the community contributors who make these models available.
        """
        alert.addButton(withTitle: "I Understand")
        alert.addButton(withTitle: "Quit").keyEquivalent = "\u{1b}"
        if Bundle.main.url(forResource: "LICENSE", withExtension: nil) != nil {
            let license = NSButton(title: "Read the MIT License", target: self, action: #selector(openLicense))
            license.bezelStyle = .inline
            license.sizeToFit()
            alert.accessoryView = license
        }
        return alert
    }

    @objc private func openLicense() {
        if let url = Bundle.main.url(forResource: "LICENSE", withExtension: nil) {
            NSWorkspace.shared.open(url)
        }
    }
}
