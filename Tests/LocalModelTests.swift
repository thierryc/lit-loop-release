import AppKit
import SwiftUI
import XCTest
import Hummingbird
import HTTPTypes
@testable import Lit_Loop

@MainActor
final class LocalModelTests: XCTestCase {
    func testExistingLibraryAndInterruptedFolderScope() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appending(path: "example.gguf")
        try Data("GGUF".utf8).write(to: file)
        let id = UUID()
        let legacy = try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "file": file.absoluteString])
        let imported = try JSONDecoder().decode(LocalModel.self, from: legacy)
        XCTAssertFalse(imported.isMLX)
        XCTAssertEqual(imported.id, id)
        XCTAssertNil(imported.catalogID)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        defaults.set(try JSONEncoder().encode([imported]), forKey: "models")
        defaults.set(id.uuidString, forKey: "selectedModel")
        let state = LoopState(defaults: defaults, integration: .init(support: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        XCTAssertNotEqual(state.selectedID, id)
        XCTAssertEqual(state.models, [imported])
        XCTAssertTrue(state.mlxModels.isEmpty)
        XCTAssertTrue(state.recommended.flatMap(\.files).allSatisfy { !$0.name.hasSuffix(".gguf") })
        state.remove(imported)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        let partial = root.appending(path: ".download-" + UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: partial, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appending(path: ".download-" + UUID().uuidString), withDestinationURL: partial)
        XCTAssertEqual(ModelStorage.interrupted(in: root).map(\.lastPathComponent), [partial.lastPathComponent])
        let lease = try XCTUnwrap(ModelDownloads.lockStaging(partial))
        defer { close(lease) }
        XCTAssertTrue(ModelStorage.interrupted(in: root).isEmpty)
    }

    func testLegacyShardsAndMLXSelection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["old-00001-of-00002.gguf", "old-00002-of-00002.gguf", "other-00002-of-00002.gguf"]
            .map { root.appending(path: $0) }
        for file in files { try Data("GGUF".utf8).write(to: file) }
        let legacy = try LocalModel(file: files[0], catalogID: "old")
        XCTAssertEqual(legacy.filesToReveal.map { $0.resolvingSymlinksInPath().path }, files.prefix(2).map { $0.resolvingSymlinksInPath().path })
        XCTAssertTrue(try XCTUnwrap(legacy.llamaPreset).contains(files[0].path(percentEncoded: false)))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        defaults.set(try JSONEncoder().encode([legacy]), forKey: "models")
        defaults.set(legacy.id.uuidString, forKey: "selectedModel")
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root))
        state.addModels([files[0]])
        XCTAssertEqual(state.models.count, 1)
        XCTAssertNotEqual(state.selectedID, legacy.id)
        XCTAssertTrue(state.notice?.contains("Llama App") == true)
        if NativeModel.supportsMLX {
            try Data(#"{"model_type":"qwen2"}"#.utf8).write(to: root.appending(path: "config.json"))
            for name in ["tokenizer.json", "weights.safetensors"] { try Data().write(to: root.appending(path: name)) }
            state.addModels([root])
            XCTAssertTrue(state.selectedModel?.isMLX == true)
            XCTAssertTrue(state.canStart)
        }
        state.remove(legacy)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testManagedOllamaRestartConfirmation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard NativeModel.systemUnavailable == nil, let client = env["LIT_LOOP_CODEX_CLIENT"] else {
            throw XCTSkip("Requires Apple Intelligence and Codex")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let ollama = root.appending(path: ".ollama")
        try FileManager.default.createDirectory(at: ollama, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appending(path: "config.toml"))
        try Data(#"{"OPENAI_API_KEY":"fixture-only"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try Data(#"{"integrations":{"chatgpt":{"models":["qwen3:latest"]}}}"#.utf8).write(to: ollama.appending(path: "config.json"))
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: root.appending(path: "models_cache.json"))
        let suite = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root))
        state.savePort(Int.random(in: 30000...50000))
        state.selectSystem()
        await state.menuOpened()
        await state.requestPickerChange(.connection(true), confirm: { _ in false }, restart: { XCTFail("Cancelled connect restarted the client") })
        XCTAssertFalse(state.linked)
        XCTAssertEqual(try String(contentsOf: root.appending(path: "config.toml"), encoding: .utf8), "")
        var restarts = 0
        await state.requestPickerChange(.connection(true), confirm: { _ in true }, restart: { restarts += 1 })
        XCTAssertTrue(state.managesCompanionModels, state.notice ?? "")
        await state.requestPickerChange(.ollama(true), confirm: { _ in
            XCTAssertTrue(state.ollamaSwitchIsOn)
            XCTAssertFalse(state.ollamaEnabled)
            return false
        }, restart: { XCTFail("Cancelled") })
        XCTAssertFalse(state.ollamaSwitchIsOn)
        XCTAssertFalse(state.ollamaEnabled)
        XCTAssertNil(defaults.object(forKey: "integrations.ollama.enabled"))
        await state.requestPickerChange(.ollama(true), confirm: { action in XCTAssertEqual(action, "add Ollama models"); return true }, restart: { restarts += 1 })
        XCTAssertTrue(state.ollamaEnabled, state.ollamaMessage ?? "")
        XCTAssertEqual(state.ollamaMessage, "Ollama configuration is enabled.")
        let rpc = try CodexRPC(executable: URL(filePath: client), home: root)
        defer { rpc.close() }
        XCTAssertEqual(try rpc.modelIDs().last, "qwen3:latest")
        await state.requestPickerChange(.ollama(false), confirm: { _ in
            XCTAssertFalse(state.ollamaSwitchIsOn)
            XCTAssertTrue(state.ollamaEnabled)
            return false
        }, restart: { XCTFail("Cancelled") })
        XCTAssertTrue(state.ollamaSwitchIsOn)
        XCTAssertTrue(defaults.bool(forKey: "integrations.ollama.enabled"))
        XCTAssertEqual(try rpc.modelIDs().last, "qwen3:latest")
        await state.requestPickerChange(.ollama(false), confirm: { _ in true }, restart: { restarts += 1 })
        XCTAssertFalse(state.ollamaEnabled)
        XCTAssertEqual(restarts, 3)
        await state.setCodexConnection(false)
        await state.stop()
        while state.phase == .stopping { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(state.managesCompanionModels)
    }

    func testRestartReopensSameBundleAndDeliversCodexWindowURL() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let bundle = root.appending(path: "Restart Fixture.app")
        let contents = bundle.appending(path: "Contents")
        let bin = contents.appending(path: "MacOS/fixture")
        try fm.createDirectory(at: bin.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let identifier = "studio.litsquare.restart-fixture." + UUID().uuidString
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "fixture", "CFBundlePackageType": "APPL",
                    "CFBundleName": "Restart Fixture", "LSUIElement": true] as [String: Any]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        let source = root.appending(path: "fixture.m")
        try """
        #import <AppKit/AppKit.h>
        @interface Fixture : NSObject <NSApplicationDelegate>
        @end
        @implementation Fixture
        - (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
            NSURL *dir = [NSBundle.mainBundle.bundleURL URLByDeletingLastPathComponent];
            NSURL *once = [dir URLByAppendingPathComponent:@"exit-once"];
            if ([NSFileManager.defaultManager fileExistsAtPath:once.path]) {
                [NSFileManager.defaultManager removeItemAtURL:once error:nil];
                [app terminate:nil];
                return;
            }
            [urls.firstObject.absoluteString writeToURL:[dir URLByAppendingPathComponent:@"received-url"]
                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        @end
        int main(void) {
            @autoreleasepool {
                NSApplication *app = [NSApplication sharedApplication];
                Fixture *delegate = [Fixture new];
                app.delegate = delegate;
                [app run];
            }
            return 0;
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let status = try RuntimeCommand.run(URL(filePath: "/usr/bin/clang"), [source.path, "-framework", "AppKit", "-o", bin.path],
                                            log: .nullDevice, timeout: 30)
        XCTAssertEqual(status, 0)
        let original = try await NSWorkspace.shared.openApplication(at: bundle, configuration: .init())
        defer { for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) { _ = app.terminate() } }
        let marker = root.appending(path: "received-url")
        try Data().write(to: root.appending(path: "exit-once"))
        try await ChatGPTRestart.restart(original, at: bundle)
        XCTAssertTrue(original.isTerminated)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "codex://threads/new?mode=codex")
        let next = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first { !$0.isTerminated })
        XCTAssertNotEqual(original.processIdentifier, next.processIdentifier)

        // The user may quit ChatGPT while a picker update is still applying.
        try fm.removeItem(at: marker)
        XCTAssertTrue(next.terminate())
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !next.isTerminated && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(next.isTerminated)
        try await ChatGPTRestart.restart(next, at: bundle)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "codex://threads/new?mode=codex")
    }

    func testRestartDialogMatchesNativeAlert() throws {
        let alert = ChatGPTRestart.alert(for: "add Ollama models")
        let reference = NSAlert()
        reference.icon = NSApp.applicationIconImage
        reference.messageText = "Restart ChatGPT to add Ollama models?"
        reference.informativeText = "ChatGPT must restart to add Ollama models. Any running task will stop."
        reference.addButton(withTitle: "Restart ChatGPT")
        reference.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        reference.layout()
        XCTAssertEqual(alert.messageText, reference.messageText)
        XCTAssertEqual(alert.informativeText, reference.informativeText)
        XCTAssertEqual(alert.buttons.map(\.title), ["Restart ChatGPT", "Cancel"])
        XCTAssertEqual(alert.icon, NSApp.applicationIconImage)
        RunLoop.main.perform(inModes: [.modalPanel]) {
            MainActor.assumeIsolated {
                defer { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
                XCTAssertEqual(alert.window.frame.size, reference.window.frame.size)
                XCTAssertEqual(alert.buttons.map(\.frame), reference.buttons.map(\.frame))
                guard let text = alert.window.contentView?.subviews.compactMap({ $0 as? NSTextField })
                    .first(where: { $0.stringValue == reference.informativeText })?.attributedStringValue else {
                    return XCTFail("Missing restart explanation")
                }
                let range = (text.string as NSString).range(of: "Any running task will stop.")
                let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                XCTAssertTrue(font?.fontDescriptor.symbolicTraits.contains(.bold) == true)
            }
        }
        XCTAssertEqual(alert.runModal(), .alertSecondButtonReturn)
    }

    func testQuitWarningOffersCancelAndExplainsReconnection() {
        let alert = LoopAppDelegate.quitConfirmationAlert()
        XCTAssertEqual(alert.messageText, "Disconnect ChatGPT and quit Lit Loop?")
        XCTAssertTrue(alert.informativeText.contains("Apps → ChatGPT → Connect"))
        XCTAssertTrue(alert.informativeText.contains("leave ChatGPT open"))
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Disconnect and Quit"])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\u{1b}")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
        XCTAssertTrue(alert.buttons.last?.hasDestructiveAction == true)

        let shared = LoopAppDelegate.quitConfirmationAlert(keepPicker: true)
        XCTAssertEqual(shared.buttons.map(\.title), ["Cancel", "Quit Lit Loop"])
        XCTAssertTrue(shared.informativeText.contains("ChatGPT will stay open and keep its model list"))
        XCTAssertTrue(shared.informativeText.contains("Reopen Lit Loop"))
    }

    func testRegularApplication() {
        XCTAssertEqual(NSApp.activationPolicy(), .regular)
    }

    func testFirstRunAcknowledgmentPersistsOnlyAfterConfirmation() throws {
        let suite = "LitLocalLoop.FirstRunTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notice = FirstRunNotice(defaults: defaults)

        XCTAssertFalse(notice.acknowledge {
            XCTAssertFalse(notice.acknowledge {
                XCTFail("An already open acknowledgment must not display a second alert.")
                return true
            })
            return false
        })
        XCTAssertTrue(notice.acknowledge { true })
        XCTAssertTrue(FirstRunNotice(defaults: defaults).acknowledge {
            XCTFail("An accepted acknowledgment must not display on another launch.")
            return false
        })
        let alert = notice.makeAlert()
        XCTAssertEqual(alert.buttons.map(\.title), ["I Understand", "Quit"])
        XCTAssertEqual((alert.accessoryView as? NSButton)?.title, "Read the MIT License")
    }

    func testSettingsRoutePersistsBeforeOpeningTheMainWindow() throws {
        let suite = "LitLocalLoop.SidebarTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let navigation = WindowNavigation(defaults: defaults)
        XCTAssertEqual(navigation.section, .installedModels)
        navigation.section = .apps
        XCTAssertEqual(WindowNavigation(defaults: defaults).section, .apps)

        var windowOpens = 0
        navigation.openSettings {
            XCTAssertEqual(navigation.section, .settings)
            XCTAssertEqual(WindowNavigation(defaults: defaults).section, .settings)
            windowOpens += 1
        }
        XCTAssertEqual(windowOpens, 1)
        defaults.set("Chat", forKey: AppSection.preference)
        XCTAssertEqual(WindowNavigation(defaults: defaults).section, .installedModels)
    }

    func testModelSidebarMigrationAndDownloadFocus() throws {
        let suite = "LitLocalLoop.ModelSidebarTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Models", forKey: AppSection.preference)
        let navigation = WindowNavigation(defaults: defaults)
        XCTAssertEqual(navigation.section, .installedModels)

        let model = try XCTUnwrap(CatalogModel.all.first)
        navigation.showDiscover(downloadID: model.id)
        XCTAssertEqual(navigation.section, .discover)
        XCTAssertEqual(navigation.downloadFocus?.modelID, model.id)
        XCTAssertEqual(WindowNavigation(defaults: defaults).section, .discover)

        let firstFocus = navigation.downloadFocus
        navigation.showDiscover(downloadID: model.id)
        XCTAssertNotEqual(navigation.downloadFocus, firstFocus)
        navigation.section = .installedModels
        XCTAssertNil(navigation.downloadFocus)
        XCTAssertEqual(WindowNavigation(defaults: defaults).section, .installedModels)
    }

    func testSidebarDestinationsRenderDuringLoginItemLookup() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let started = expectation(description: "Login item lookup started")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let login = LoginItemSetting {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            if gate.wait(timeout: .now() + 8) == .timedOut { XCTFail("Navigation waited for the login item") }
            return .notRegistered
        }
        let state = LoopState(defaults: defaults, integration: .init(support: root, codexHome: root),
                              defaultModelDirectory: root, loginItem: login)
        let navigation = WindowNavigation(defaults: defaults)
        let host = NSHostingController(rootView: Dashboard(state: state, navigation: navigation))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 920, height: 630))
        window.makeKeyAndOrderFront(nil)

        func sidebar(in view: NSView) -> NSOutlineView? {
            if let outline = view as? NSOutlineView { return outline }
            return view.subviews.lazy.compactMap { sidebar(in: $0) }.first
        }
        host.view.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(sidebar(in: host.view))
        func select(_ section: AppSection) async throws {
            let row = try XCTUnwrap(AppSection.allCases.firstIndex(of: section))
            let start = ContinuousClock.now
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            repeat {
                try await Task.sleep(for: .milliseconds(5))
                host.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if navigation.section == section && window.title == section.rawValue {
                    print("Sidebar to \(section.rawValue), destination displayed after \(start.duration(to: .now))")
                    return
                }
            } while start.duration(to: .now) < .seconds(2)
            XCTFail("\(section.rawValue) did not appear while the login item lookup was pending")
        }
        try await select(.settings)
        await fulfillment(of: [started], timeout: 2)
        try await select(.apps)
        try await select(.help)
        try await select(.installedModels)
        try await select(.discover)
        try await select(.installedModels)
        XCTAssertNil(login.status)
    }

    func testMissingPathOnMountedVolumeIsDistinctFromDisconnectedDrive() throws {
        let current = FileManager.default.temporaryDirectory
        let uuid = try XCTUnwrap(try current.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let snapshot = ModelVolumeSnapshot()
        XCTAssertFalse(snapshot.isDisconnected(current.appending(path: UUID().uuidString), volumeID: uuid))
        let absentDrive = URL(filePath: "/Volumes/" + UUID().uuidString + "/Models", directoryHint: .isDirectory)
        XCTAssertTrue(snapshot.isDisconnected(absentDrive, volumeID: UUID().uuidString))
        XCTAssertTrue(snapshot.isDisconnected(absentDrive, volumeID: nil))
    }

    func testRestoreCodexProvider() async throws {
        guard let path = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] else { throw XCTSkip("Supply an installed Codex executable") }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "config.toml")
        try "model = \"original-model\"\n".write(to: file, atomically: true, encoding: .utf8)
        let integration = CodexIntegration(support: root.appending(path: "app"), codexHome: root)
        let exe = URL(filePath: path)
        let port = Int.random(in: 30000...50000)
        let endpoint = LocalResponsesClient.endpoint(port: port)
        let bridge = NativeBridge(alias: "lit-loop-test", token: "test-key", port: port) { _ in
            AsyncThrowingStream { $0.finish() }
        }
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let server = Task {
            do { try await bridge.run { signal.yield(()); signal.finish() } }
            catch { signal.finish(throwing: error) }
        }
        defer { server.cancel() }
        for try await _ in ready { break }
        try await Task.detached {
            let before = try CodexRPC(executable: exe, home: root)
            defer { before.close() }
            let cloud = try before.modelIDs(provider: "openai")
            XCTAssertTrue(cloud.contains { $0.hasPrefix("gpt-") })
            try integration.enable(executable: exe, alias: "lit-loop-test", endpoint: endpoint, apiKey: "test-key")
            // A second home can have identical settings, for example after copying a profile.
            let otherHome = root.appending(path: "other-home")
            try FileManager.default.createDirectory(at: otherHome, withIntermediateDirectories: true)
            let otherFile = otherHome.appending(path: "config.toml")
            try FileManager.default.copyItem(at: file, to: otherFile)
            let originalBytes = try Data(contentsOf: otherFile)
            let other = CodexIntegration(support: root.appending(path: "app"), codexHome: otherHome)
            XCTAssertThrowsError(try other.disable(executable: exe)) { error in
                XCTAssertTrue(error.localizedDescription.contains("another Codex config file"))
            }
            XCTAssertTrue(integration.hasSettings)
            XCTAssertEqual(try Data(contentsOf: otherFile), originalBytes)
            let after = try CodexRPC(executable: exe, home: root)
            defer { after.close() }
            XCTAssertEqual(try after.modelIDs(provider: "openai"), cloud)
            XCTAssertEqual(try after.modelIDs(provider: CodexIntegration.provider), ["lit-loop-test"])
            let config = try after.userConfig()
            XCTAssertTrue(config.value(at: "model_provider") is NSNull)
            XCTAssertTrue(config.value(at: "model_catalog_json") is NSNull)
            XCTAssertEqual(config.value(at: "model") as? String, "original-model")
            try integration.selectProvider(local: true, executable: exe)
            let local = try CodexRPC(executable: exe, home: root)
            defer { local.close() }
            XCTAssertEqual(try local.modelIDs(), ["lit-loop-test"])
            XCTAssertEqual(try local.userConfig().value(at: "model") as? String, "lit-loop-test")
            try integration.selectProvider(local: false, executable: exe)
            let openAI = try CodexRPC(executable: exe, home: root)
            defer { openAI.close() }
            XCTAssertEqual(try openAI.modelIDs(), cloud)
            XCTAssertEqual(try openAI.userConfig().value(at: "model") as? String, "original-model")
            try integration.selectProvider(local: true, executable: exe)
            XCTAssertTrue(integration.hasSettings)
            XCTAssertEqual(integration.recordedAlias, "lit-loop-test")
            try integration.disable(executable: exe)
        }.value
        XCTAssertFalse(integration.hasSettings)
        let restored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(restored.contains("original-model"))
        XCTAssertFalse(restored.contains("test-key"))
        XCTAssertFalse(restored.contains(CodexIntegration.provider))
    }

    func testSharedPickerRoutesAndRestores() async throws {
        guard let path = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] else { throw XCTSkip("Requires Codex") }
        let exe = URL(filePath: path)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let upstream = Router()
        upstream.post("api/codex/v1/responses") { req, _ -> Response in
            guard req.headers[.authorization] == nil, req.headers[HTTPField.Name("ChatGPT-Account-ID")!] == nil else { return Response(status: .unauthorized) }
            let body = try await req.body.collect(upTo: 2048)
            return Response(status: .ok, body: .init(byteBuffer: body))
        }
        upstream.post("v1/responses") { req, _ -> Response in
            if req.headers[.authorization] == nil && req.headers[HTTPField.Name("ChatGPT-Account-ID")!] == nil {
                let body = try await req.body.collect(upTo: 2048)
                return Response(status: .ok, body: .init(byteBuffer: body))
            }
            guard req.headers[.authorization] == "Bearer fixture-apple",
                  req.headers[HTTPField.Name("ChatGPT-Account-ID")!] == nil else { return Response(status: .unauthorized) }
            return Response(status: .ok, body: .init(byteBuffer: .init(string: "apple backend")))
        }
        let (ports, signal) = AsyncStream<Int>.makeStream()
        let app = Application(router: upstream, configuration: .init(address: .hostname("127.0.0.1", port: 0))) { channel in
            if let port = channel.localAddress?.port { signal.yield(port) }
            signal.finish()
        }
        let backend = Task { defer { signal.finish() }; try await app.run() }
        defer { backend.cancel() }
        var iterator = ports.makeAsyncIterator()
        let port = await iterator.next()
        let host = "http://127.0.0.1:" + String(try XCTUnwrap(port))
        let catalog = root.appending(path: "ollama-launch-models.json")
        func row(_ id: String, priority: Int) -> [String: Any] {
            var entry = (CodexIntegration.modelCatalog(alias: id, name: id, context: 4096)["models"] as! [[String: Any]])[0]
            entry["priority"] = priority
            return entry
        }
        let openAI = [row("gpt-fixture", priority: 1), row("cloud-fixture", priority: 2)]
        let cache = root.appending(path: "models_cache.codex_work_desktop.json")
        try JSONSerialization.data(withJSONObject: ["models": openAI]).write(to: cache)
        try Data(#"{"OPENAI_API_KEY":"fixture-local-only"}"#.utf8).write(to: root.appending(path: "auth.json"))
        let originals = [row("gpt-oss:20b", priority: 0), row("retired-cloud", priority: 9)] + openAI
        let originalBytes = try JSONSerialization.data(withJSONObject: ["models": originals])
        try originalBytes.write(to: catalog)
        try Data(#"{"models":[{"slug":"gpt-oss:20b"}]}"#.utf8).write(to: root.appending(path: "ollama-launch-codex-routing.json"))
        let config = root.appending(path: "config.toml")
        try #"model = "cloud-fixture""#.appending("\nopenai_base_url = \"\(host)/api/codex/v1\"\nmodel_catalog_json = \"\(catalog.path)\"\n")
            .write(to: config, atomically: true, encoding: .utf8)
        let integration = CodexIntegration(support: root.appending(path: "support"), codexHome: root)
        let initialStatus = try integration.ollamaStatus(executable: exe)
        XCTAssertEqual(initialStatus.pickerCatalog, catalog)
        XCTAssertTrue(initialStatus.connected)
        let inventory = Data(#"{"data":[{"id":"gpt-oss:20b","context_length":8192,"status":{"value":"unloaded"}},{"id":"gpt-oss:20b"},{"id":"speech","architecture":{"output_modalities":["audio"]}}]}"#.utf8)
        let llama = try LlamaServerCatalog.decode(inventory, port: XCTUnwrap(port))
        XCTAssertEqual(llama.models.count, 1)
        XCTAssertEqual(llama.models.first?.context, 8192)
        let started = try await integration.connect(executable: exe, models: [.init(alias: "lit-loop-test", name: "Apple Intelligence", context: 4096)], endpoint: URL(string: host + "/v1")!, apiKey: "fixture-apple", includeOllama: true, llama: llama)
        let listener = try XCTUnwrap(started)
        defer { listener.cancelForegroundListener() }
        let rpc = try CodexRPC(executable: exe, home: root)
        defer { rpc.close() }
        let sharedStatus = try integration.ollamaStatus(executable: exe)
        XCTAssertEqual(sharedStatus.pickerCatalog, catalog)
        XCTAssertFalse(sharedStatus.connected)
        XCTAssertEqual(try rpc.modelIDs(), ["cloud-fixture", "gpt-fixture", "lit-loop-test", "gpt-oss:20b", "llama.cpp/gpt-oss:20b"])
        XCTAssertEqual(try rpc.userConfig().value(at: "model") as? String, "cloud-fixture")
        for id in ["gpt-oss:20b", "lit-loop-test", "llama.cpp/gpt-oss:20b"] {
            var req = URLRequest(url: listener.endpoint.appending(path: "responses"))
            req.httpMethod = "POST"
            req.setValue("Bearer fixture-codex", forHTTPHeaderField: "Authorization")
            req.setValue("fixture-account", forHTTPHeaderField: "ChatGPT-Account-ID")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["model": id])
            let (data, response) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            if id == "lit-loop-test" { XCTAssertEqual(String(decoding: data, as: UTF8.self), "apple backend") }
            else if id == "llama.cpp/gpt-oss:20b" {
                let received = try JSONDecoder().decode([String: String].self, from: data)
                XCTAssertEqual(received["model"], "gpt-oss:20b")
            } else { XCTAssertEqual(data, req.httpBody) }
        }
        _ = try await integration.refreshPicker(executable: exe, models: [.init(alias: "lit-loop-test", name: "Apple Intelligence", context: 4096)], includeOllama: false, listener: listener)
        let standalone = try CodexRPC(executable: exe, home: root)
        defer { standalone.close() }
        XCTAssertEqual(try standalone.modelIDs(), ["cloud-fixture", "gpt-fixture", "lit-loop-test"])
        let standaloneRoutes = await listener.routing.routes
        XCTAssertNil(standaloneRoutes.upstream(for: "gpt-oss:20b"))
        XCTAssertNil(standaloneRoutes.upstream(for: "llama.cpp/gpt-oss:20b"))
        // A collision on re-enable must leave the active standalone catalog and routes intact.
        try JSONSerialization.data(withJSONObject: ["models": originals + [row("lit-loop-test", priority: 3)]]).write(to: catalog)
        do {
            _ = try await integration.refreshPicker(executable: exe, models: [.init(alias: "lit-loop-test", name: "Apple Intelligence", context: 4096)], includeOllama: true, listener: listener)
            XCTFail("Expected a conflicting model ID to be rejected.")
        } catch {
            let routes = await listener.routing.routes
            XCTAssertEqual(routes, standaloneRoutes)
        }
        try originalBytes.write(to: catalog)
        try JSONSerialization.data(withJSONObject: ["models": [openAI[1], row("new-cloud", priority: 3)]]).write(to: cache, options: .atomic)
        let changed = try await integration.refreshPicker(executable: exe, models: [.init(alias: "lit-loop-test", name: "Apple Intelligence", context: 4096)], includeOllama: true, listener: listener)
        XCTAssertTrue(changed)
        let refreshed = try CodexRPC(executable: exe, home: root)
        defer { refreshed.close() }
        XCTAssertEqual(try refreshed.modelIDs(), ["cloud-fixture", "new-cloud", "lit-loop-test", "gpt-oss:20b"])
        // An intervening edit to a managed key takes precedence on removal.
        try refreshed.write(["openai_base_url": "http://localhost:29100/custom", "model": "new-cloud"], using: refreshed.userConfig())
        try integration.disable(executable: exe)
        try await listener.stop()
        let restored = try rpc.userConfig()
        XCTAssertEqual(restored.value(at: "openai_base_url") as? String, "http://localhost:29100/custom")
        XCTAssertEqual(restored.value(at: "model_catalog_json") as? String, catalog.path)
        XCTAssertEqual(restored.value(at: "model") as? String, "new-cloud")
        XCTAssertTrue(restored.value(at: "features.enable_request_compression") is NSNull)
        XCTAssertEqual(try Data(contentsOf: catalog), originalBytes)
    }

    func testOllamaPreferenceAndStandalonePicker() async throws {
        guard let path = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] else { throw XCTSkip("Requires Codex") }
        let exe = URL(fileURLWithPath: path)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "config.toml")
        let catalog = root.appending(path: "ollama-launch-models.json")
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "Cloud", context: 4096, to: catalog)
        try Data().write(to: file)
        let integration = CodexIntegration(support: root.appending(path: "support"), codexHome: root)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "integrations.ollama.enabled") // Previous releases stored an independent switch.
        let state = LoopState(defaults: defaults, integration: integration)
        await state.menuOpened()
        XCTAssertFalse(state.ollamaDetected)
        let settings = "openai_base_url = \"http://127.0.0.1:11434/api/codex/v1\"\nmodel_catalog_json = \"\(catalog.path)\"\n"
        try settings.write(to: file, atomically: true, encoding: .utf8)
        await state.menuOpened()
        XCTAssertTrue(state.ollamaDetected)
        XCTAssertTrue(state.ollamaEnabled)
        let ollamaHome = root.appending(path: ".ollama")
        try FileManager.default.createDirectory(at: ollamaHome, withIntermediateDirectories: true)
        try Data(#"{"integrations":{"chatgpt":{"models":["qwen3:latest"],"onboarded":true}}}"#.utf8)
            .write(to: ollamaHome.appending(path: "config.json"))
        try Data().write(to: file)
        await state.menuOpened()
        XCTAssertTrue(state.ollamaDetected)
        XCTAssertFalse(state.ollamaEnabled)
        let controller = MenuBarController(state: state, navigation: WindowNavigation(defaults: defaults),
                                           defaults: defaults, openMainWindow: {})
        let browse = try XCTUnwrap(controller.menu.item(withTitle: "Browse models"))
        XCTAssertEqual(browse.subtitle, "Full catalog on the web")
        XCTAssertNotNil(browse.action)
        let codex = try XCTUnwrap(controller.menu.item(withTitle: "ChatGPT"))
        XCTAssertEqual(codex.state, state.linked ? .on : .off)
        for title in ["Ollama", "llama.cpp", "Claude", "Connection help"] {
            XCTAssertNil(controller.menu.item(withTitle: title))
        }
        await state.requestPickerChange(.ollama(true), confirm: { _ in XCTFail("External configuration is read-only"); return false }, restart: { XCTFail() })
        XCTAssertFalse(state.ollamaEnabled)
        try settings.write(to: file, atomically: true, encoding: .utf8)
        await state.menuOpened()
        XCTAssertTrue(state.ollamaEnabled)
        XCTAssertNil(state.ollamaMessage)
        let relaunched = LoopState(defaults: defaults, integration: integration)
        await relaunched.menuOpened()
        XCTAssertTrue(relaunched.ollamaEnabled)
        XCTAssertNil(relaunched.ollamaMessage)
        try Data().write(to: file)
        await relaunched.menuOpened()
        XCTAssertTrue(relaunched.ollamaDetected)
        XCTAssertFalse(relaunched.ollamaEnabled)
        try settings.write(to: file, atomically: true, encoding: .utf8)
        await relaunched.menuOpened()
        XCTAssertTrue(relaunched.ollamaDetected)
        XCTAssertTrue(relaunched.ollamaEnabled)
        XCTAssertNil(relaunched.ollamaMessage)
        try Data().write(to: file)
        // Synthetic API credentials exercise account/read without a network chat.
        try Data(#"{"OPENAI_API_KEY":"fixture-test-key"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try FileManager.default.copyItem(at: catalog, to: root.appending(path: "models_cache.codex_work_desktop.json"))
        let started = try await integration.connect(executable: exe, models: [.init(alias: "lit-loop-test", name: "Local", context: 4096)],
                                                    endpoint: URL(string: "http://127.0.0.1:29199/v1")!, apiKey: "local")
        let listener = try XCTUnwrap(started)
        defer { listener.cancelForegroundListener() }
        let routes = await listener.routing.routes
        XCTAssertEqual(routes.upstream(for: "gpt-fixture")?.absoluteString, "https://api.openai.com/v1")
        XCTAssertNil(routes.upstream(for: "gpt-oss:20b"))
        let rpc = try CodexRPC(executable: exe, home: root)
        defer { rpc.close() }
        XCTAssertEqual(try rpc.modelIDs(), ["gpt-fixture", "lit-loop-test"])
        XCTAssertTrue(try rpc.userConfig().value(at: "model") is NSNull)
        XCTAssertTrue(try rpc.userConfig().value(at: "features.enable_request_compression") is NSNull)
        // A new integration instance recovers the previous run's journal.
        try CodexIntegration(support: root.appending(path: "support"), codexHome: root).disable(executable: exe)
        let restored = try rpc.userConfig()
        XCTAssertTrue(restored.value(at: "openai_base_url") is NSNull)
        XCTAssertTrue(restored.value(at: "model_catalog_json") is NSNull)
        XCTAssertTrue(restored.value(at: "model") is NSNull)
    }

    func testStartupRecoversStoppedPickerAfterUserEditsEndpoint() async throws {
        try await exerciseInterruptedPicker(editEndpoint: true)
    }

    func testStartupRestoresOwnedStoppedPickerWhenItsPortWasReused() async throws {
        try await exerciseInterruptedPicker(editEndpoint: false)
    }

    private func exerciseInterruptedPicker(editEndpoint: Bool) async throws {
        guard let client = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] else {
            throw XCTSkip("Supply the installed Codex client")
        }
        let exe = URL(filePath: client)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let configFile = root.appending(path: "config.toml")
        try "model = \"gpt-fixture\"\n".write(to: configFile, atomically: true, encoding: .utf8)
        try Data(#"{"OPENAI_API_KEY":"local-test"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: root.appending(path: "models_cache.json"))
        let integration = CodexIntegration(support: root.appending(path: "app"), codexHome: root)
        let connection = try await integration.connect(executable: exe, models: [.init(alias: "lit-loop-apple", name: "Apple Intelligence", context: 4096)],
                                                      endpoint: LocalResponsesClient.endpoint(port: 18080), apiKey: "fixture")
        let listener = try XCTUnwrap(connection)
        // Simulate losing the process after persisting its configuration, without running Disconnect.
        try await listener.stop()
        XCTAssertTrue(integration.hasSettings)
        XCTAssertFalse(integration.recordedListenerIsRunning)
        var unrelatedServer: Task<Void, Never>?
        defer { unrelatedServer?.cancel() }
        if !editEndpoint {
            let oldPort = try XCTUnwrap(listener.endpoint.port)
            let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
            let app = Application(router: Router(), configuration: .init(address: .hostname("127.0.0.1", port: oldPort))) { _ in
                signal.yield(())
                signal.finish()
            }
            unrelatedServer = Task {
                do { try await app.run() } catch { signal.finish(throwing: error) }
                signal.finish()
            }
            for try await _ in ready { break }
            XCTAssertTrue(integration.recordedListenerIsRunning)
        }
        let hasActivePicker = await integration.hasActiveRecordedConnection()
        XCTAssertFalse(hasActivePicker)
        let editor = try CodexRPC(executable: exe, home: root)
        defer { editor.close() }
        let laterEndpoint = "http://127.0.0.1:29999/edited/v1"
        if editEndpoint {
            try editor.write(["openai_base_url": laterEndpoint], using: editor.userConfig())
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reopened = LoopState(defaults: defaults, integration: integration, findCodexExecutable: { exe })
        XCTAssertTrue(reopened.hasCodexConnectionToRestore)
        reopened.startCatalogMonitor()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while reopened.hasCodexConnectionToRestore && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(reopened.linked, reopened.notice ?? "")
        XCTAssertFalse(reopened.managesCompanionModels)
        XCTAssertFalse(integration.hasSettings)
        let after = try editor.userConfig()
        XCTAssertEqual(after.value(at: "openai_base_url") as? String, editEndpoint ? laterEndpoint : nil)
        XCTAssertEqual(after.value(at: "model") as? String, "gpt-fixture")
        XCTAssertTrue(after.value(at: "model_catalog_json") is NSNull)
        XCTAssertNotNil(Bundle.main.url(forResource: "codex-recovery", withExtension: "md"))
        let ready = await reopened.prepareToQuit()
        XCTAssertTrue(ready, reopened.notice ?? "")
    }

    func testQuitRestoresSharedPickerAndRequiresExplicitReconnect() async throws {
        try await exerciseSharedPickerShutdown(.normal)
    }

    func testQuitKeepsSharedPickerAvailableWhenRestoreFailsAndCanRetry() async throws {
        try await exerciseSharedPickerShutdown(.corruptReceipt)
    }

    func testQuitRestoresSharedPickerWhileRequestIsActive() async throws {
        try await exerciseSharedPickerShutdown(.activeRequest)
    }

    func testQuitKeepsBackgroundPickerAndReopeningResumesAtSameAddress() async throws {
        try await exerciseSharedPickerShutdown(.background)
    }

    func testBackgroundRouterKeepsCloudRequestsWorkingWhenLocalModelsArePaused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let worker = PickerWorker(executable: executable, support: root)
        let picker = BackgroundPicker(support: root, service: worker.service)
        let router = Router()
        router.post("v1/responses") { request, _ in
            Response(status: .ok, body: .init(byteBuffer: .init(string: request.headers[.authorization] ?? "")))
        }
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        let upstream = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0))) { channel in
            if let port = channel.localAddress?.port { ready.yield(port) }
            ready.finish()
        }
        let task = Task {
            do { try await upstream.run() } catch { ready.finish(throwing: error) }
            ready.finish()
        }
        defer { task.cancel() }
        var iterator = ports.makeAsyncIterator()
        let availablePort = try await iterator.next()
        let endpoint = LocalResponsesClient.endpoint(port: try XCTUnwrap(availablePort))
        let runtime = SharedPickerRouter.Runtime(endpoint: endpoint, key: "local-key")
        let routes = SharedPickerRouter.Routes(openAI: endpoint, openAIModels: ["gpt-fixture"], ollama: nil,
                                              ollamaModels: [], localModels: ["lit-loop-test"])
        addTeardownBlock { try await worker.stop() }
        let connection = try await picker.start(routes: routes, runtime: runtime)
        let local = try await pickerResponse(at: connection.endpoint, model: "lit-loop-test")
        XCTAssertEqual(local.status, 200)
        XCTAssertEqual(local.body, "Bearer local-key")

        try picker.pause(at: connection.endpoint)
        let cloud = try await pickerResponse(at: connection.endpoint, model: "gpt-fixture")
        XCTAssertEqual(cloud.status, 200)
        XCTAssertEqual(cloud.body, "Bearer fixture-client")
        let paused = try await pickerResponse(at: connection.endpoint, model: "lit-loop-test")
        XCTAssertEqual(paused.status, 503)
        XCTAssertTrue(paused.body.contains("Open Lit Loop to use this local model."))
        try await connection.stop()
    }

    func testRestoreRereadsCodexConfigAfterVersionConflict() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let config = root.appending(path: "config.toml")
        try Data().write(to: config)
        let applied = ["model_catalog_json": "/fixture/lit-loop.json", "openai_base_url": "http://127.0.0.1:29999/v1"]
        let originalCatalog = "/fixture/before.json"
        let original = ["model_catalog_json": originalCatalog, "openai_base_url": "http://127.0.0.1:11434/api/codex/v1"]
        let receipt = root.appending(path: "codex-restore.json")
        try JSONSerialization.data(withJSONObject: [
            "configPath": config.resolvingSymlinksInPath().path, "version": 2, "original": original, "applied": applied
        ]).write(to: receipt)
        let fixtureState = root.appending(path: "fixture-state.json")
        try JSONSerialization.data(withJSONObject: ["version": "1", "values": applied]).write(to: fixtureState)

        let executable = root.appending(path: "fixture-codex")
        try #"""
        #!/usr/bin/python3
        import json
        import os
        from pathlib import Path
        import sys

        home = Path(os.environ["CODEX_HOME"])
        state_path = home / "fixture-state.json"
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            state = json.loads(state_path.read_text())
            version, values = state["version"], state["values"]
            response = {"id": request["id"], "result": {}}
            if request["method"] == "config/read":
                response["result"] = {"config": values, "layers": [{
                    "name": {"type": "user", "file": str(home / "config.toml")},
                    "version": version, "config": values
                }]}
            elif request["method"] == "config/batchWrite":
                params = request["params"]
                edits = {edit["keyPath"]: edit["value"] for edit in params["edits"]}
                if version == "1" and params["expectedVersion"] == "1":
                    values["openai_base_url"] = "http://127.0.0.1:29998/edited/v1"
                    state["version"] = "2"
                    response = {"id": request["id"], "error": {
                        "code": -32600,
                        "message": "Configuration was modified since last read. Fetch latest version and retry.",
                        "data": {"config_write_error_code": "configVersionConflict"}
                    }}
                elif version == "2" and params["expectedVersion"] == "2" and set(edits) == {"model_catalog_json"}:
                    values.update(edits)
                    state["version"] = "3"
                else:
                    response = {"id": request["id"], "error": {"message": "Unsafe restore retry"}}
                state_path.write_text(json.dumps(state))
            print(json.dumps(response), flush=True)
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let integration = CodexIntegration(support: root, codexHome: root)
        try integration.disable(executable: executable)
        XCTAssertFalse(integration.hasSettings)
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureState)) as? [String: Any])
        XCTAssertEqual(result["version"] as? String, "3")
        XCTAssertEqual(result["values"] as? [String: String], [
            "openai_base_url": "http://127.0.0.1:29998/edited/v1",
            "model_catalog_json": originalCatalog
        ])
    }

    private enum SharedPickerShutdownCase {
        case normal, corruptReceipt, activeRequest, background
    }

    private func exerciseSharedPickerShutdown(_ scenario: SharedPickerShutdownCase) async throws {
        guard let client = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"],
              NativeModel.systemUnavailable == nil || NativeModel.supportsMLX else {
            throw XCTSkip("Requires Codex and an available local chat runtime")
        }
        let exe = URL(filePath: client), fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try fm.removeItem(at: root)
        }
        let support = root.appending(path: "app")
        let receipt = support.appending(path: "codex-restore.json")
        let configFile = root.appending(path: "config.toml")
        let catalog = root.appending(path: "ollama-launch-models.json")
        let upstream = scenario == .activeRequest ? try await suspendedPickerUpstream() : nil
        defer { upstream?.task.cancel() }
        let originalEndpoint = "http://127.0.0.1:\(upstream?.port ?? 29999)/api/codex/v1"
        let fixtureOllamaModel = "lit-loop-shutdown-fixture"
        try "model = \"gpt-fixture\"\nopenai_base_url = \"\(originalEndpoint)\"\nmodel_catalog_json = \"\(catalog.path)\"\n"
            .write(to: configFile, atomically: true, encoding: .utf8)
        try Data(#"{"OPENAI_API_KEY":"local-test"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: catalog)
        try fm.copyItem(at: catalog, to: root.appending(path: "models_cache.json"))
        let originalIDs = upstream == nil ? ["gpt-fixture"] : ["gpt-fixture", fixtureOllamaModel]
        if upstream != nil {
            let cloud = CodexIntegration.modelEntry(alias: "gpt-fixture", name: "GPT", context: 4096, supportsImages: false, supportsAudio: false)
            var ollama = CodexIntegration.modelEntry(alias: fixtureOllamaModel, name: "Ollama Fixture", context: 4096, supportsImages: false, supportsAudio: false)
            ollama["description"] = "Ollama model"
            ollama["priority"] = 2
            try JSONSerialization.data(withJSONObject: ["models": [cloud, ollama]]).write(to: catalog, options: .atomic)
        }
        let worker = PickerWorker(executable: try XCTUnwrap(Bundle.main.executableURL), support: support)
        addTeardownBlock { try await worker.stop() }
        let integration = CodexIntegration(support: support, codexHome: root,
                                           backgroundPickerService: scenario == .background ? worker.service : nil)
        let models = root.appending(path: "models")
        let state = LoopState(defaults: defaults, integration: integration, defaultModelDirectory: models,
                              findCodexExecutable: { exe })
        addTeardownBlock { @MainActor in _ = await state.prepareToQuit() }
        if NativeModel.systemUnavailable != nil {
            // Connecting publishes metadata without loading the placeholder weights.
            let model = root.appending(path: "fixture-model")
            try fm.createDirectory(at: model, withIntermediateDirectories: false)
            try Data(#"{"model_type":"qwen2"}"#.utf8).write(to: model.appending(path: "config.json"))
            for name in ["tokenizer.json", "weights.safetensors"] { try Data().write(to: model.appending(path: name)) }
            state.addModels([model])
        }
        state.startCatalogMonitor()
        await state.setCodexConnection(true)
        XCTAssertTrue(state.managesCompanionModels, state.notice ?? "")
        XCTAssertTrue(state.hasCodexConnectionToRestore)
        let firstListener = try sharedPickerAddress(executable: exe, home: root)
        XCTAssertNotEqual(firstListener.absoluteString, originalEndpoint)
        let connectedStatus = try await sharedPickerStatus(firstListener)
        XCTAssertEqual(connectedStatus, 426)
        let hasActivePicker = await integration.hasActiveRecordedConnection()
        XCTAssertTrue(hasActivePicker)

        if scenario == .background {
            try await verifyBackgroundQuit(state, defaults: defaults, integration: integration, executable: exe, home: root,
                                           models: models, address: firstListener, originalEndpoint: originalEndpoint,
                                           originalIDs: originalIDs)
            return
        }

        if scenario == .corruptReceipt {
            let goodReceipt = try Data(contentsOf: receipt)
            defer { try? goodReceipt.write(to: receipt, options: .atomic) }
            for damagedReceipt in [Data("{}".utf8), nil] {
                if let damagedReceipt {
                    try damagedReceipt.write(to: receipt, options: .atomic)
                } else {
                    try fm.removeItem(at: receipt)
                }
                let ready = await state.prepareToQuit()
                XCTAssertFalse(ready)
                XCTAssertTrue(state.hasCodexConnectionToRestore)
                XCTAssertTrue(state.managesCompanionModels)
                XCTAssertNotNil(state.notice)
                XCTAssertEqual(try sharedPickerAddress(executable: exe, home: root), firstListener)
                let statusAfterFailure = try await sharedPickerStatus(firstListener)
                XCTAssertEqual(statusAfterFailure, 426)
            }
        }

        let session = URLSession(configuration: .ephemeral)
        var inFlight: Task<(Data, URLResponse), Error>?
        defer {
            inFlight?.cancel()
            session.invalidateAndCancel()
        }
        if let upstream {
            var request = URLRequest(url: firstListener.appending(path: "responses"), timeoutInterval: 15)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": fixtureOllamaModel, "input": "synthetic request"])
            inFlight = Task {
                defer { upstream.signal.finish() }
                return try await session.data(for: request)
            }
            var requests = upstream.requests.makeAsyncIterator()
            let received = await requests.next()
            _ = try XCTUnwrap(received, "The shared picker did not forward the request to the suspended loopback fixture")
        }

        let quitStart = ContinuousClock.now
        let ready = await state.prepareToQuit()
        XCTAssertTrue(ready, state.notice ?? "")
        if let inFlight {
            XCTAssertLessThan(quitStart.duration(to: .now), .seconds(6), "Quit waited for the suspended upstream response")
            if let (_, response) = try? await inFlight.value {
                XCTAssertNotEqual((response as? HTTPURLResponse)?.statusCode, 204, "The request completed normally instead of being interrupted")
            }
        }
        XCTAssertFalse(state.linked)
        XCTAssertFalse(state.hasCodexConnectionToRestore)
        XCTAssertFalse(fm.fileExists(atPath: receipt.path))
        let firstPort = try XCTUnwrap(firstListener.port)
        XCTAssertNoThrow(try LoopbackPort.check(firstPort))

        let freshClient = try CodexRPC(executable: exe, home: root)
        defer { freshClient.close() }
        let restored = try freshClient.userConfig()
        XCTAssertEqual(restored.value(at: "model") as? String, "gpt-fixture")
        XCTAssertEqual(restored.value(at: "openai_base_url") as? String, originalEndpoint)
        XCTAssertEqual(restored.value(at: "model_catalog_json") as? String, catalog.path)
        XCTAssertEqual(try freshClient.modelIDs(), originalIDs)

        let relaunched = LoopState(defaults: defaults, integration: integration, defaultModelDirectory: models,
                                   findCodexExecutable: { exe })
        addTeardownBlock { @MainActor in _ = await relaunched.prepareToQuit() }
        relaunched.startCatalogMonitor()
        await relaunched.menuOpened()
        XCTAssertFalse(relaunched.linked, relaunched.notice ?? "")
        XCTAssertFalse(relaunched.hasCodexConnectionToRestore)
        XCTAssertFalse(fm.fileExists(atPath: receipt.path))
        XCTAssertEqual(try sharedPickerAddress(executable: exe, home: root).absoluteString, originalEndpoint)

        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !relaunched.canChangeConnection && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        await relaunched.setCodexConnection(true)
        XCTAssertTrue(relaunched.managesCompanionModels, relaunched.notice ?? "")
        let newListener = try sharedPickerAddress(executable: exe, home: root)
        XCTAssertNotEqual(newListener, firstListener)
        let reconnectedStatus = try await sharedPickerStatus(newListener)
        XCTAssertEqual(reconnectedStatus, 426)
        let relaunchedReady = await relaunched.prepareToQuit()
        XCTAssertTrue(relaunchedReady, relaunched.notice ?? "")
        XCTAssertEqual(try sharedPickerAddress(executable: exe, home: root).absoluteString, originalEndpoint)
    }

    private func verifyBackgroundQuit(_ state: LoopState, defaults: UserDefaults, integration: CodexIntegration,
                                      executable: URL, home: URL, models: URL, address: URL, originalEndpoint: String,
                                      originalIDs: [String]) async throws {
        let client = try CodexRPC(executable: executable, home: home)
        defer { client.close() }
        let modelIDs = try client.modelIDs()
        let localID = try XCTUnwrap(modelIDs.first { $0.hasPrefix("lit-loop-") })
        XCTAssertTrue(state.keepsCodexPickerOnQuit)
        let ready = await state.prepareToQuit()
        XCTAssertTrue(ready, state.notice ?? "")
        XCTAssertTrue(integration.hasSettings)
        XCTAssertEqual(try sharedPickerAddress(executable: executable, home: home), address)
        let fresh = try CodexRPC(executable: executable, home: home)
        defer { fresh.close() }
        XCTAssertEqual(try fresh.modelIDs(), modelIDs)
        let paused = try await pickerResponse(at: address, model: localID)
        XCTAssertEqual(paused.status, 503)
        XCTAssertTrue(paused.body.contains("lit_loop_closed"))

        let reopened = LoopState(defaults: defaults, integration: integration, defaultModelDirectory: models,
                                 findCodexExecutable: { executable })
        addTeardownBlock { @MainActor in _ = await reopened.prepareToQuit() }
        reopened.startCatalogMonitor()
        let deadline = ContinuousClock.now + .seconds(10)
        while !reopened.managesCompanionModels && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(reopened.managesCompanionModels, reopened.notice ?? "")
        while !reopened.canChangeConnection && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(try sharedPickerAddress(executable: executable, home: home), address)
        // Availability is observable without loading the fixture model's placeholder weights.
        let attached = try await pickerResponse(at: address, model: localID, path: "unsupported")
        XCTAssertEqual(attached.status, 501)

        await reopened.setCodexConnection(false)
        XCTAssertFalse(integration.hasSettings, reopened.notice ?? "")
        XCTAssertEqual(try sharedPickerAddress(executable: executable, home: home).absoluteString, originalEndpoint)
        let restored = try CodexRPC(executable: executable, home: home)
        defer { restored.close() }
        XCTAssertEqual(try restored.modelIDs(), originalIDs)
        XCTAssertNoThrow(try LoopbackPort.check(try XCTUnwrap(address.port)))
    }

    private func pickerResponse(at address: URL, model: String, path: String = "responses") async throws -> (status: Int, body: String) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: address.appending(path: path), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer fixture-client", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model])
        let (data, response) = try await session.data(for: request)
        return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    private actor PickerWorker {
        let executable: URL
        let support: URL
        private var process: Process?

        init(executable: URL, support: URL) {
            self.executable = executable
            self.support = support
        }

        nonisolated var service: BackgroundPicker.Service {
            .init(start: { try await self.start() }, stop: { try await self.stop() })
        }

        private func start() throws {
            let child = Process()
            child.executableURL = executable
            child.arguments = [BackgroundPicker.launchArgument, support.path]
            child.standardOutput = FileHandle.nullDevice
            try child.run()
            process = child
        }

        func stop() async throws {
            guard let process else { return }
            let deadline = ContinuousClock.now + .seconds(4)
            while process.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            if process.isRunning {
                process.terminate()
                throw LoopError("The test router did not stop after its settings were removed.")
            }
        }
    }

    private func suspendedPickerUpstream() async throws -> (port: Int, task: Task<Void, Never>, requests: AsyncStream<Void>, signal: AsyncStream<Void>.Continuation) {
        let (requests, received) = AsyncStream<Void>.makeStream()
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        let router = Router()
        router.post("api/codex/v1/responses") { _, _ -> Response in
            received.yield(())
            received.finish()
            try await Task.sleep(for: .seconds(10))
            return Response(status: .noContent)
        }
        let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0))) { channel in
            if let port = channel.localAddress?.port { ready.yield(port) }
            ready.finish()
        }
        let task = Task {
            do { try await app.run() } catch { ready.finish(throwing: error) }
            ready.finish()
        }
        var iterator = ports.makeAsyncIterator()
        do {
            let port = try await iterator.next()
            let availablePort = try XCTUnwrap(port)
            return (availablePort, task, requests, received)
        } catch {
            task.cancel()
            throw error
        }
    }

    private func sharedPickerAddress(executable: URL, home: URL) throws -> URL {
        let rpc = try CodexRPC(executable: executable, home: home)
        defer { rpc.close() }
        let address = try XCTUnwrap(try rpc.userConfig().value(at: "openai_base_url") as? String)
        return try XCTUnwrap(URL(string: address))
    }

    private func sharedPickerStatus(_ address: URL) async throws -> Int {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: address.appending(path: "responses"), timeoutInterval: 2)
        let (_, response) = try await session.data(for: request)
        return try XCTUnwrap(response as? HTTPURLResponse).statusCode
    }

    func testLegacySharedPickerPreferenceAndRestore() async throws {
        guard let path = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] else { throw XCTSkip("Requires Codex") }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let exe = URL(fileURLWithPath: path), base = "http://127.0.0.1:49195/old/v1"
        let originalBase = "http://127.0.0.1:11434/api/codex/v1"
        let catalog = root.appending(path: "shared-picker-models.json")
        try CodexIntegration.writeCatalog(alias: "gpt-example", name: "GPT", context: 4096, to: catalog)
        let applied: [String: Any] = ["openai_base_url": base, "model_catalog_json": catalog.path,
                                      "model": "gpt-example", "features.enable_request_compression": false]
        let original: [String: Any] = ["openai_base_url": originalBase, "model_catalog_json": NSNull(),
                                       "model": NSNull(), "features.enable_request_compression": NSNull()]
        let receipt = root.appending(path: "codex-restore.json")
        try JSONSerialization.data(withJSONObject: ["alias": "lit-loop-test", "original": original, "applied": applied]).write(to: receipt)
        try "model = \"user-edit\"\nopenai_base_url = \"\(base)\"\nmodel_catalog_json = \"\(catalog.path)\"\n[features]\nenable_request_compression = false\n"
            .write(to: root.appending(path: "config.toml"), atomically: true, encoding: .utf8)
        let integration = CodexIntegration(support: root, codexHome: root)
        let suite = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = LoopState(defaults: defaults, integration: integration)
        XCTAssertFalse(state.ollamaEnabled)
        XCTAssertNil(state.ollamaMessage)
        state.startCatalogMonitor()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while state.linked && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(state.linked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        XCTAssertEqual(state.phase, .stopped)
        let rpc = try CodexRPC(executable: exe, home: root)
        defer { rpc.close() }
        let result = try rpc.userConfig()
        XCTAssertEqual(result.value(at: "model") as? String, "user-edit")
        XCTAssertEqual(result.value(at: "openai_base_url") as? String, originalBase)
        XCTAssertTrue(result.value(at: "features.enable_request_compression") is NSNull)
        XCTAssertTrue(result.value(at: "model_catalog_json") is NSNull)
        XCTAssertFalse(integration.hasSettings)
    }

    func testOllamaContextMetadataKeepsAllocationAndModelLimitsSeparate() throws {
        let running = try OllamaContextReport.decodeRunning(Data("""
            {"models":[{"name":"gpt-oss:20b","context_length":16384},{"model":"qwen3:latest"}]}
            """.utf8))
        XCTAssertEqual(running.map(\.name), ["gpt-oss:20b", "qwen3:latest"])
        XCTAssertEqual(running[0].context, 16_384)
        XCTAssertNil(running[1].context)

        let metadata = OllamaContextReport.decodeModelLimits(Data("""
            {
              "model_info":{"general.architecture":"gptoss","gptoss.context_length":131072,"vision.context_length":512},
              "capabilities":["completion","tools"],
              "parameters":"temperature 0.8\\nnum_ctx 32768"
            }
            """.utf8))
        XCTAssertTrue(metadata.tools)
        XCTAssertEqual(metadata.maximum, 131_072)
        XCTAssertEqual(metadata.override, 32_768)

        let missing = OllamaContextReport.decodeModelLimits(Data("""
            {"model_info":{"general.architecture":"qwen3","qwen3.context_length":0}}
            """.utf8))
        XCTAssertFalse(missing.tools)
        XCTAssertNil(missing.maximum)
        XCTAssertNil(missing.override)
    }

    func testCompressedCodexBody() throws {
        let frame = try XCTUnwrap(Data(base64Encoded: "KLUv/QRYyQAAeyJtb2RlbCI6ImxpdC1sb29wLXRlc3Qiff4wc4w="))
        let decoded = try SharedPickerRouter.decodeZstd(.init(bytes: frame), limit: 100)
        XCTAssertEqual(String(buffer: decoded), #"{"model":"lit-loop-test"}"#)
        XCTAssertThrowsError(try SharedPickerRouter.decodeZstd(.init(bytes: frame), limit: 4))
        XCTAssertThrowsError(try SharedPickerRouter.decodeZstd(.init(bytes: frame.dropLast()), limit: 100))
    }

    func testSignedInGPTThroughBackgroundRouterWithLocalRuntimePaused() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["LIT_LOOP_LIVE_GPT"], let path = env["LIT_LOOP_CODEX_CLIENT"] else { throw XCTSkip("Opt-in signed-in GPT chat") }
        let exe = URL(fileURLWithPath: path)
        let rpc = try CodexRPC(executable: exe, home: nil)
        defer { rpc.close() }
        let destination = try rpc.nativeOpenAIEndpoint(config: rpc.userConfig())
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let worker = PickerWorker(executable: try XCTUnwrap(Bundle.main.executableURL), support: root)
        let picker = BackgroundPicker(support: root, service: worker.service)
        addTeardownBlock { try await worker.stop() }
        let listener = try await picker.start(routes: .init(openAI: destination, openAIModels: [id], ollama: nil, ollamaModels: []),
                                              runtime: .init(endpoint: LocalResponsesClient.endpoint(port: 29199), key: "fixture"))
        try picker.pause(at: listener.endpoint)
        let answer = root.appending(path: "answer.txt")
        let args = ["exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check", "--sandbox", "read-only",
                    "-C", root.path, "-m", id, "-c", "openai_base_url=\"\(listener.endpoint.absoluteString)\"",
                    "-o", answer.path, "Reply with only the word PONG. Do not use tools."]
        let status = try await Task.detached {
            try RuntimeCommand.run(exe, args, log: .nullDevice, timeout: 90)
        }.value
        XCTAssertEqual(status, 0)
        XCTAssertTrue((try? String(contentsOf: answer, encoding: .utf8))?.uppercased().contains("PONG") == true)
        try await listener.stop()
    }

    func testLiveSharedPickerWithAppleAndOllama() async throws {
        let env = ProcessInfo.processInfo.environment
        guard #available(macOS 26, *), NativeModel.systemUnavailable == nil,
              let ollamaID = env["LIT_LOOP_LIVE_OLLAMA"], let path = env["LIT_LOOP_CODEX_CLIENT"] else {
            throw XCTSkip("Opt-in Apple Intelligence and Ollama chat")
        }
        let exe = URL(fileURLWithPath: path)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appending(path: "config.toml"))
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: root.appending(path: "models_cache.json"))
        let ollama = root.appending(path: ".ollama")
        try FileManager.default.createDirectory(at: ollama, withIntermediateDirectories: false)
        try JSONSerialization.data(withJSONObject: ["integrations": ["chatgpt": ["models": [ollamaID]]]])
            .write(to: ollama.appending(path: "config.json"))
        try Data(#"{"OPENAI_API_KEY":"fixture-local-only"}"#.utf8).write(to: root.appending(path: "auth.json"))
        let native = try NativeModel.system()
        let port = Int.random(in: 30000...49000), alias = "lit-loop-apple", key = UUID().uuidString
        var appleRequests = 0
        let bridge = NativeBridge(alias: alias, token: key, port: port, catalogName: "Apple Intelligence", catalogContext: native.context) { body in
            appleRequests += 1
            return native.events(body)
        }
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let task = Task {
            do { try await bridge.run { signal.yield(()); signal.finish() } } catch { signal.finish(throwing: error) }
        }
        defer { task.cancel() }
        for try await _ in ready { break }
        let support = root.appending(path: "support")
        let integration = CodexIntegration(support: support, codexHome: root)
        let started = try await integration.connect(executable: exe, models: [.init(alias: alias, name: "Apple Intelligence", context: native.context)],
                                                    endpoint: LocalResponsesClient.endpoint(port: port), apiKey: key, includeOllama: true)
        let listener = try XCTUnwrap(started)
        defer { listener.cancelForegroundListener() }
        let remote = try CodexRPC(executable: exe, home: root)
        defer { remote.close() }
        let ids = try remote.modelIDs()
        XCTAssertLessThan(try XCTUnwrap(ids.firstIndex(of: alias)), try XCTUnwrap(ids.firstIndex(of: ollamaID)))
        for id in [alias, ollamaID] {
            let answer = root.appending(path: UUID().uuidString)
            let args = ["exec", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only", "-C", root.path,
                        "-m", id, "-o", answer.path, "Greet me in one short sentence."]
            let status = try await Task.detached {
                let environment = ["HOME": NSHomeDirectory(), "CODEX_HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                   "OPENAI_API_KEY": "fixture-local-only"]
                return try RuntimeCommand.run(exe, args, log: .nullDevice, timeout: 120, environment: environment)
            }.value
            XCTAssertEqual(status, 0, id)
            let reply = (try? String(contentsOf: answer, encoding: .utf8)) ?? ""
            XCTAssertFalse(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "No assistant message from " + id)
            print("\(id) smoke chat: " + String(reply.prefix(160)))
            XCTAssertGreaterThan(appleRequests, 0, "The selected Apple model must have served the first chat.")
        }
        try integration.disable(executable: exe)
        try await listener.stop()
        task.cancel()
        await task.value
        await native.release()
    }

    func testAppleSession() async throws {
        guard #available(macOS 26, *), NativeModel.systemUnavailable == nil else { throw XCTSkip("System model unavailable") }
        let model = try NativeModel.system()
        let result = try await model.respond("What is two plus two? Answer in one word.")
        XCTAssertFalse(result.isEmpty)
        await model.release()
    }

    func testOfflineMLXSession() async throws {
        guard NativeModel.supportsMLX, let path = ProcessInfo.processInfo.environment["LIT_LOOP_MLX_FIXTURE"] else {
            throw XCTSkip("Supply LIT_LOOP_MLX_FIXTURE to run local MLX inference")
        }
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let integration = CodexIntegration(support: root.appending(path: "support"), codexHome: root)
        let state = LoopState(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), integration: integration)
        state.addModels([folder])
        state.savePort(Int.random(in: 30000...50000))
        XCTAssertEqual(state.selectionName, try LocalModel(file: folder).libraryName)
        state.start()
        while state.phase == .starting { try await Task.sleep(for: .milliseconds(25)) }
        let answer = try await state.test("What is two plus two? Answer briefly.")
        XCTAssertFalse(answer.isEmpty)
        if let client = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] {
            try "model = \"gpt-fixture\"\n".write(to: root.appending(path: "config.toml"), atomically: true, encoding: .utf8)
            try Data(#"{"OPENAI_API_KEY":"fixture-local-only"}"#.utf8).write(to: root.appending(path: "auth.json"))
            try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: root.appending(path: "models_cache.json"))
            await state.setCodexConnection(true)
            XCTAssertTrue(state.sharedPicker, state.notice ?? "")
            let rpc = try CodexRPC(executable: URL(filePath: client), home: root)
            defer { rpc.close() }
            XCTAssertEqual(try rpc.modelIDs(), ["gpt-fixture"] + (NativeModel.systemUnavailable == nil ? ["lit-loop-apple"] : []) + [state.nativeAlias])
            let base = try XCTUnwrap(try rpc.userConfig().value(at: "openai_base_url") as? String)
            var request = URLRequest(url: try XCTUnwrap(URL(string: base)).appending(path: "responses"), timeoutInterval: 35)
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": state.nativeAlias, "input": "Say hello.", "tool_choice": "none", "max_output_tokens": 32])
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["status"] as? String, "completed")
            await state.setCodexConnection(false)
            XCTAssertEqual(try rpc.userConfig().value(at: "model") as? String, "gpt-fixture")
        }
        await state.stop()
    }

    func testClaudeMessagesPreserveToolHistory() throws {
        let converted = try ClaudeGateway.convert([
            "system": [["type": "text", "text": "Local instructions"]],
            "messages": [
                ["role": "user", "content": "Read the file."],
                ["role": "assistant", "content": [["type": "tool_use", "name": "Read", "id": "tool1", "input": ["path": "a"]]]],
                ["role": "user", "content": [["type": "tool_result", "tool_use_id": "tool1", "content": "found it"]]]],
            "tools": [["name": "Read", "input_schema": ["type": "object"]]], "max_tokens": 64])
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: converted) as? [String: Any])
        let items = try XCTUnwrap(request["input"] as? [[String: Any]])
        XCTAssertEqual(request["instructions"] as? String, "Local instructions")
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[1]["call_id"] as? String, "tool1")
        XCTAssertEqual(items[2]["output"] as? String, "found it")
        XCTAssertEqual(request["max_output_tokens"] as? Int, 64)
    }

    func testClaudeCodeLiveLocalSession() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let executable = env["LIT_LOOP_CLAUDE_CLIENT"] else { throw XCTSkip("Supply the Claude Code executable for a live session.") }
        let root = FileManager.default.temporaryDirectory.appending(path: "Claude's project " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = LoopState(defaults: defaults, integration: .init(support: root, codexHome: root), defaultModelDirectory: root)
        var aliases = NativeModel.systemUnavailable == nil ? ["lit-loop-apple"] : []
        if let path = env["LIT_LOOP_MLX_FIXTURE"] {
            state.addModels([URL(filePath: path, directoryHint: .isDirectory)])
            aliases.append(try XCTUnwrap(state.selectedModel?.alias))
        }
        XCTAssertFalse(aliases.isEmpty)
        let connection = try await state.connectClaude()
        do {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(connection.port)/v1/messages"))
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            let (_, unauthorized) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((unauthorized as? HTTPURLResponse)?.statusCode, 401)
            for alias in aliases {
                let script = ClaudeCodeLauncher.script(executable: URL(filePath: executable), folder: root, port: connection.port, key: connection.key, model: alias)
                let command = root.appending(path: "session.command")
                try script.write(to: command, atomically: true, encoding: .utf8)
                let reply = try await Task.detached {
                    let log = root.appending(path: "reply.log")
                    let handle = try LoopPaths.openLog(log)
                    defer { try? handle.close() }
                    let status = try RuntimeCommand.run(URL(filePath: "/bin/zsh"), [command.path, "-p", "--no-session-persistence", "What is two plus two? Answer in one word."], log: handle, timeout: 90,
                        environment: ["PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": root.path, "CLAUDE_CONFIG_DIR": root.appending(path: ".claude").path])
                    let output = try String(contentsOf: log, encoding: .utf8)
                    guard status == 0 else { throw LoopError("Claude Code exited with \(status): \(output.prefix(600))") }
                    return output
                }.value
                print("Claude Code \(alias) reply: \(reply.prefix(300))")
                XCTAssertTrue(reply.lowercased().contains("four") || reply.contains("4"), reply)
            }
        } catch {
            await state.disconnectClaude()
            throw error
        }
        await state.disconnectClaude()
        XCTAssertNil(state.claudeConnection)
        XCTAssertFalse(state.linked)
    }

    func testLiveBridgeProtocol() async throws {
        let env = ProcessInfo.processInfo.environment
        guard #available(macOS 26, *), env["LIT_LOOP_CODEX_PROBE"] == "1" else { throw XCTSkip("Opt-in live bridge test") }
        let native: NativeModel
        if let folder = env["LIT_LOOP_BRIDGE_MLX"] { native = try await .load(folder: URL(filePath: folder, directoryHint: .isDirectory)) }
        else { native = try .system() }
        let port = Int.random(in: 30000...50000)
        let key = UUID().uuidString
        let bridge = NativeBridge(alias: "lit-loop-probe", token: key, port: port, events: native.events)
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let server = Task {
            do { try await bridge.run { signal.yield(()); signal.finish() } }
            catch { signal.finish(throwing: error) }
        }
        defer { server.cancel() }
        for try await _ in ready { break }
        let endpoint = LocalResponsesClient.endpoint(port: port)
        let (_, response) = try await URLSession.shared.data(from: endpoint.appending(path: "models"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        let client = LocalResponsesClient(apiKey: key)
        try await client.checkResponses(port: port, alias: bridge.alias)
        var req = URLRequest(url: endpoint.appending(path: "responses"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": bridge.alias, "tool_choice": "none",
            "input": [
                ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Call read_verification_code and repeat the code it returns."]]],
                ["type": "function_call", "name": "read_verification_code", "call_id": "probe", "arguments": "{}"],
                ["type": "function_call_output", "call_id": "probe", "output": "The verification code is loop-d30ab194."]
            ]
        ])
        let (data, http) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((http as? HTTPURLResponse)?.statusCode, 200)
        let responseBody = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(responseBody["status"] as? String, "completed")
        if env["LIT_LOOP_BRIDGE_MLX"] == nil {
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": bridge.alias, "input": String(repeating: " word", count: native.context * 2)
            ])
            let (errorData, overflow) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((overflow as? HTTPURLResponse)?.statusCode, 400)
            let details = try XCTUnwrap(JSONSerialization.jsonObject(with: errorData) as? [String: Any])
            XCTAssertEqual((details["error"] as? [String: String])?["code"], "context_length_exceeded")
        }
        if let exe = env["LIT_LOOP_CODEX_CLIENT"] {
            do {
                try await CodexIntegration.verifyChat(executable: URL(filePath: exe), alias: bridge.alias, context: native.context, endpoint: endpoint, key: key)
                print("Isolated Codex chat passed")
            } catch { print("Isolated Codex chat result: " + error.localizedDescription) }
        }
        server.cancel()
        await server.value
        await native.release()
    }

    func testBridgeCancelsGenerationOnDisconnect() async throws {
        let cancelled = XCTestExpectation(description: "Generator cancelled after the HTTP client disconnects")
        let bridge = NativeBridge(alias: "cancel-test", token: "test", port: Int.random(in: 30000...50000)) { _ in
            AsyncThrowingStream { continuation in
                let work = Task {
                    continuation.yield(NativeEvent.text("hello"))
                    do { try await Task.sleep(for: .seconds(20)) }
                    catch { cancelled.fulfill() }
                    continuation.finish()
                }
                continuation.onTermination = { _ in work.cancel() }
            }
        }
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let server = Task {
            do { try await bridge.run { signal.yield(()); signal.finish() } }
            catch { signal.finish(throwing: error) }
        }
        defer { server.cancel() }
        for try await _ in ready { break }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: LocalResponsesClient.endpoint(port: bridge.port).appending(path: "responses"))
        request.httpMethod = "POST"
        request.setValue("Bearer test", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": bridge.alias, "input": "hello", "stream": true])
        let (bytes, _) = try await session.bytes(for: request)
        for try await line in bytes.lines where line == "event: response.output_text.delta" {
            bytes.task.cancel()
            break
        }
        let result = await XCTWaiter.fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(result, .completed)
        server.cancel()
        await server.value
    }

    func testDashboardConnectionShowsProgressFromStopped() async throws {
        guard ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_PROBE"] == "1",
              let client = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"],
              NativeModel.systemUnavailable == nil else { throw XCTSkip("Requires Apple Intelligence and Codex") }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appending(path: "config.toml"))
        try Data(#"{"OPENAI_API_KEY":"fixture-local-only"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: root.appending(path: "models_cache.json"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "app"), codexHome: root))
        let folders = ["LIT_LOOP_MLX_FIXTURE", "LIT_LOOP_SECOND_MLX_FIXTURE"]
            .compactMap { ProcessInfo.processInfo.environment[$0] }
        state.addModels(folders.map { URL(filePath: $0, directoryHint: .isDirectory) })
        XCTAssertEqual(state.mlxModels.count, folders.count)
        state.selectSystem()
        state.savePort(Int.random(in: 30000...50000))
        XCTAssertEqual(state.phase, .stopped)
        XCTAssertTrue(state.canChangeConnection)
        var sawConnectionProgress = false
        let monitor = Task {
            while !Task.isCancelled {
                XCTAssertFalse(state.checkingTools)
                if state.connectionActivity != nil {
                    sawConnectionProgress = true
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        await state.setCodexConnection(true)
        monitor.cancel()
        XCTAssertTrue(sawConnectionProgress)
        XCTAssertNil(state.connectionActivity)
        XCTAssertTrue(state.linked, state.notice ?? "")
        XCTAssertTrue(state.sharedPicker)
        let models = state.mlxModels
        let aliases = models.map(\.alias)
        var ids = ["lit-loop-apple"] + aliases
        if aliases.count > 1, let first = aliases.first { ids.append(first) }
        if !aliases.isEmpty { ids.append("lit-loop-apple") }
        var resident: String?
        let rpc = try CodexRPC(executable: URL(filePath: client), home: root)
        defer { rpc.close() }
        XCTAssertEqual(try rpc.modelIDs(), ["gpt-fixture", "lit-loop-apple"] + aliases)
        for (index, alias) in ids.enumerated() {
            let answer = root.appending(path: "answer-\(index).txt")
            let status = try await Task.detached {
                let environment = ["HOME": NSHomeDirectory(), "CODEX_HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                   "OPENAI_API_KEY": "fixture-local-only"]
                return try RuntimeCommand.run(URL(filePath: client), ["exec", "--ephemeral", "--skip-git-repo-check",
                    "--sandbox", "read-only", "-C", root.path, "-m", alias, "-o", answer.path,
                    "Say Hello in one short sentence."], log: .nullDevice, timeout: 90, environment: environment)
            }.value
            XCTAssertEqual(status, 0, alias)
            let greeting = (try? String(contentsOf: answer, encoding: .utf8)) ?? ""
            XCTAssertFalse(greeting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, alias)
            if aliases.contains(alias) { resident = alias }
            for model in models {
                XCTAssertEqual(state.codexStatus(for: model), model.alias == resident ? "Loaded" : "Available on demand")
            }
        }
        await state.setCodexConnection(false)
        XCTAssertFalse(state.linked)
        XCTAssertNil(state.connectionActivity)
        XCTAssertTrue(state.canChangeConnection)
        await state.stop()
    }

    func testNativeBridgeWithInstalledCodex() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIT_LOOP_CODEX_PROBE"] == "1" else { throw XCTSkip("Opt-in live Codex test") }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let state = LoopState(defaults: defaults, integration: .init(support: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        if let path = env["LIT_LOOP_BRIDGE_MLX"] {
            state.addModels([URL(filePath: path, directoryHint: .isDirectory)])
        } else {
            guard NativeModel.systemUnavailable == nil else { throw XCTSkip("System model unavailable") }
            state.selectSystem()
        }
        state.savePort(Int.random(in: 30000...50000))
        state.start()
        while state.phase == .starting { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(state.phase, .running)
        do {
            try await state.testTools()
        } catch {
            XCTFail("Live Codex tool check failed: \(error.localizedDescription)")
        }
        await state.stop()
        XCTAssertEqual(state.phase, .stopped)
    }
}

extension LocalModelTests {
    @MainActor
    func testLiveLlamaPickerSwitch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["LIT_LOOP_LIVE_LLAMA"], let client = env["LIT_LOOP_CODEX_CLIENT"] else {
            throw XCTSkip("Requires a running Llama App with the chosen GGUF model")
        }
        let runningApps = NSWorkspace.shared.runningApplications
        let llamaOnly = runningApps.filter { $0.bundleIdentifier == CompanionApp.llama.bundleID }
        let withoutLlama = runningApps.filter { $0.bundleIdentifier != CompanionApp.llama.bundleID }
        XCTAssertTrue(CompanionApp.llama.isRunning(in: llamaOnly))
        XCTAssertFalse(CompanionApp.ollama.isRunning(in: llamaOnly))
        XCTAssertFalse(CompanionApp.llama.isRunning(in: withoutLlama))
        XCTAssertEqual(CompanionApp.ollama.isRunning(in: withoutLlama), CompanionApp.ollama.isRunning(in: runningApps))
        XCTAssertFalse(CompanionApp.ollama.isRunning(in: []))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appending(path: "config.toml"))
        try Data(#"{"OPENAI_API_KEY":"local-test"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try CodexIntegration.writeCatalog(alias: "gpt-fixture", name: "GPT", context: 4096, to: root.appending(path: "models_cache.json"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root))
        await state.setCodexConnection(true)
        addTeardownBlock { @MainActor in await state.setCodexConnection(false) }
        let exe = URL(filePath: client)
        func modelIDs() throws -> [String] {
            let rpc = try CodexRPC(executable: exe, home: root)
            defer { rpc.close() }
            return try rpc.modelIDs()
        }
        let original = try modelIDs()
        let alias = "llama.cpp/" + id
        await state.requestPickerChange(.llama(true), confirm: { _ in
            XCTAssertTrue(state.llamaSwitchIsOn)
            return false
        }, restart: { XCTFail("Cancelled") })
        XCTAssertFalse(state.llamaSwitchIsOn)
        XCTAssertEqual(try modelIDs(), original)
        await state.requestPickerChange(.llama(true), confirm: { _ in true }, restart: {})
        XCTAssertTrue(state.llamaEnabled, state.notice ?? "")
        XCTAssertTrue(try modelIDs().contains(alias))
        let output = root.appending(path: "answer.txt")
        let status = try await Task.detached {
            try RuntimeCommand.run(exe, ["exec", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only",
                "-C", root.path, "-m", alias, "-o", output.path, "Reply with a short greeting."],
                log: .nullDevice, timeout: 90,
                environment: ["CODEX_HOME": root.path, "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "OPENAI_API_KEY": "local-test"])
        }.value
        XCTAssertEqual(status, 0)
        XCTAssertFalse((try String(contentsOf: output, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        await state.requestPickerChange(.llama(false), confirm: { _ in true }, restart: {})
        XCTAssertFalse(state.llamaEnabled)
        XCTAssertEqual(try modelIDs(), original)
    }
}
