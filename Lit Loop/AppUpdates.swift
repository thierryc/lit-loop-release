import Combine
import Sparkle
import SwiftUI

@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdates()
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticInstalls = false

    override init() {
        super.init()
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticInstalls)
    }

    func start() { controller.startUpdater() }
    func check() { controller.checkForUpdates(nil) }
    func setAutomaticChecks(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }
    func setAutomaticInstalls(_ enabled: Bool) { controller.updater.automaticallyDownloadsUpdates = enabled }

    // Only the signed feed's inline notes are used. Archive requests use GitHub's binary API.
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool { false }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        Self.prepareArchive(request)
    }

    static func prepareArchive(_ request: NSMutableURLRequest) {
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        guard let url = request.url, url.scheme == "https", url.host == "api.github.com",
              url.port == nil, url.path.range(of: #"^/repos/thierryc/lit-loop-release/releases/assets/[0-9]+$"#, options: .regularExpression) != nil else { return }
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
    }
}

struct UpdateSettings: View {
    @ObservedObject private var updates = AppUpdates.shared

    var body: some View {
        Section("Software updates") {
            Toggle("Check for updates automatically", isOn: Binding(get: { updates.automaticChecks }, set: updates.setAutomaticChecks))
            Toggle("Download and install updates automatically", isOn: Binding(get: { updates.automaticInstalls }, set: updates.setAutomaticInstalls))
                .disabled(!updates.automaticChecks)
            Button("Check for Updates…", action: updates.check).disabled(!updates.canCheck)
        }
    }
}

struct UpdateMenuButton: View {
    @ObservedObject private var updates = AppUpdates.shared
    var body: some View {
        Button("Check for Updates…", action: updates.check).disabled(!updates.canCheck)
    }
}
