import Combine
import Security
import Sparkle
import SwiftUI

@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdates()
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticInstalls = false
    @Published private(set) var hasPrivateAccess = false

    private var privateFeed: PrivateUpdateFeed?
    private var accessToken: String?
    @Published private(set) var accessIssue: String?
    @Published private(set) var changingAccess = false

    func start() async {
        do { try await configureAccess(UpdateCredential.read() ?? "", persist: false) }
        catch { accessIssue = error.localizedDescription }
        controller.startUpdater()
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticInstalls)
    }

    func check() { controller.checkForUpdates(nil) }
    func setAutomaticChecks(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }
    func setAutomaticInstalls(_ enabled: Bool) { controller.updater.automaticallyDownloadsUpdates = enabled }

    func setPrivateAccess(_ input: String) async throws {
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw LoopError("Enter a GitHub access token without spaces.")
        }
        try await configureAccess(token, persist: true)
    }

    private func configureAccess(_ token: String, persist: Bool) async throws {
        guard !changingAccess else { throw LoopError("Private update access is being changed.") }
        changingAccess = true
        defer { changingAccess = false }
        let next = token.isEmpty ? nil : try await PrivateUpdateFeed.start(token: token)
        do {
            if persist { try UpdateCredential.save(token) }
        } catch {
            next?.task.cancel()
            throw error
        }
        privateFeed?.task.cancel()
        privateFeed = next
        accessToken = token.isEmpty ? nil : token
        hasPrivateAccess = !token.isEmpty
        accessIssue = nil
    }

    func feedURLString(for updater: SPUUpdater) -> String? { privateFeed?.url.absoluteString }

    // Only the signed feed's inline notes are used. Archive requests use GitHub's binary API.
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool { false }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        Self.prepareArchive(request, token: accessToken)
    }

    static func prepareArchive(_ request: NSMutableURLRequest, token: String?) {
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        guard let url = request.url, url.scheme == "https", url.host == "api.github.com",
              url.port == nil, url.path.range(of: #"^/repos/thierryc/lit-loop-release/releases/assets/[0-9]+$"#, options: .regularExpression) != nil else { return }
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    }
}

@MainActor
private enum UpdateCredential {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "studio.litsquare.LitLocalLoop.github-updates",
        kSecAttrAccount as String: "thierryc/lit-loop-release"
    ]

    static func read() throws -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func save(_ token: String) throws {
        if token.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        } else {
            let data = [kSecValueData as String: Data(token.utf8)]
            let status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
            if status == errSecItemNotFound {
                var entry = query.merging(data) { _, value in value }
                entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                try check(SecItemAdd(entry as CFDictionary, nil))
            } else { try check(status) }
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw LoopError((SecCopyErrorMessageString(status, nil) as String?) ?? "Couldn’t access the update credential in Keychain.")
        }
    }
}

struct UpdateSettings: View {
    @ObservedObject private var updates = AppUpdates.shared
    @State private var token = ""
    @State private var error: String?

    var body: some View {
        Section("Software updates") {
            Toggle("Check for updates automatically", isOn: Binding(get: { updates.automaticChecks }, set: updates.setAutomaticChecks))
            Toggle("Download and install updates automatically", isOn: Binding(get: { updates.automaticInstalls }, set: updates.setAutomaticInstalls))
                .disabled(!updates.automaticChecks)
            Button("Check for Updates…", action: updates.check).disabled(!updates.canCheck)
            DisclosureGroup("Private GitHub access") {
                Text("For private releases, use a fine-grained GitHub token with read access to the contents of thierryc/lit-loop-release.")
                    .font(.callout).foregroundStyle(.secondary)
                SecureField("Read-only GitHub token", text: $token)
                HStack {
                    Button(updates.hasPrivateAccess ? "Replace Token" : "Save Token") { Task { await store(token) } }
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if updates.hasPrivateAccess { Button("Remove Token") { Task { await store("") } } }
                }
                .disabled(updates.changingAccess)
                if let error = error ?? updates.accessIssue { Text(error).foregroundStyle(.secondary) }
            }
        }
    }

    private func store(_ value: String) async {
        do {
            try await updates.setPrivateAccess(value)
            token = ""
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

struct UpdateMenuButton: View {
    @ObservedObject private var updates = AppUpdates.shared
    var body: some View {
        Button("Check for Updates…", action: updates.check).disabled(!updates.canCheck)
    }
}
