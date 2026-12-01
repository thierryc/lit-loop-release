import Foundation
import XCTest
@testable import Lit_Loop

@MainActor
final class ModelLibraryTests: XCTestCase {
    func testDownloadURLsMatchOnlyPinnedQwenModels() throws {
        let entries = CatalogModel.all.filter(\.recommendedForPicker)
        XCTAssertEqual(entries.count, 3)
        for entry in entries {
            let link = "litloop://download?repo=\(entry.repository)&revision=\(entry.revision)"
            XCTAssertEqual(try CatalogModel.model(forDownloadURL: XCTUnwrap(URL(string: link))).id, entry.id)
        }

        let entry = try XCTUnwrap(entries.first)
        let base = "litloop://download?repo=\(entry.repository)"
        let valid = base + "&revision=" + entry.revision
        for link in [base, base + "&revision=main", base + "&revision=" + entries[1].revision,
                     valid + "&repo=another/model", valid + "#fragment",
                     valid.replacingOccurrences(of: "download?", with: "download/other?"),
                     valid.replacingOccurrences(of: "download?", with: "user@download?"),
                     valid.replacingOccurrences(of: entry.repository, with: "https://example.com/model")] {
            XCTAssertThrowsError(try CatalogModel.model(forDownloadURL: XCTUnwrap(URL(string: link))), link)
        }
        let other = try XCTUnwrap(CatalogModel.all.first { !$0.recommendedForPicker })
        let otherLink = "litloop://download?repo=\(other.repository)&revision=\(other.revision)"
        XCTAssertThrowsError(try CatalogModel.model(forDownloadURL: XCTUnwrap(URL(string: otherLink))))
    }

    func testHuggingFaceLinksResolveTheRepositoryAndRevision() async throws {
        let home = "https://huggingface.co/mlx-community/Qwen2.5-0.5B-Instruct-4bit"
        let link = try HuggingFaceModelLink("  " + home + "/tree/main?tab=files\n")
        XCTAssertEqual(link.repository, "mlx-community/Qwen2.5-0.5B-Instruct-4bit")
        XCTAssertEqual(link.revision, "main")
        let entry = try await link.resolve()
        XCTAssertEqual(entry.id, "qwen25-05b-mlx")
        for invalid in ["https://elsewhere.test/owner/model", home + "/blob/main/config.json",
                        "https://huggingface.co/datasets/example", "https://huggingface.co/owner/%2e%2e"] {
            XCTAssertThrowsError(try HuggingFaceModelLink(invalid))
        }
    }

    func testHuggingFaceSnapshotRequiresMLXAndRootWeights() throws {
        let link = try HuggingFaceModelLink("https://huggingface.co/acme/model")
        let hash = String(repeating: "a", count: 40)
        let weights = String(repeating: "b", count: 64)
        var metadata: [String: Any] = [
            "id": "acme/model", "sha": hash, "tags": ["mlx"],
            "siblings": [["rfilename": "config.json", "size": 2, "blobId": hash],
                         ["rfilename": "tokenizer.json", "size": 2, "blobId": hash],
                         ["rfilename": "model.safetensors", "size": 100, "lfs": ["sha256": weights]],
                         ["rfilename": "other/model.safetensors", "size": 100],
                         ["rfilename": "convert.py", "size": 10]]
        ]
        func resolve() throws -> CatalogModel {
            try link.manifest(from: JSONSerialization.data(withJSONObject: metadata))
        }
        let model = try resolve()
        XCTAssertEqual(model.downloadBytes, 104)
        XCTAssertEqual(model.files.first?.checksum, .gitBlob(hash))
        XCTAssertEqual(model.files.last?.checksum, .sha256(weights))
        let pinned = try HuggingFaceModelLink("https://huggingface.co/acme/model/tree/" + String(repeating: "b", count: 40))
        XCTAssertThrowsError(try pinned.manifest(from: JSONSerialization.data(withJSONObject: metadata)))
        metadata["tags"] = ["gguf"]
        XCTAssertThrowsError(try resolve())
        metadata["tags"] = ["mlx"]
        metadata["siblings"] = []
        XCTAssertThrowsError(try resolve())
    }

    func testHubCacheUsesConfiguredDirectory() {
        let paths = ["HF_HUB_CACHE": "/modern", "HUGGINGFACE_HUB_CACHE": "/legacy",
                     "HF_HOME": "/home/hf", "XDG_CACHE_HOME": "/xdg"]
        var environment = paths
        for (key, expected) in [("HF_HUB_CACHE", "/modern"), ("HUGGINGFACE_HUB_CACHE", "/legacy"),
                                ("HF_HOME", "/home/hf/hub"), ("XDG_CACHE_HOME", "/xdg/huggingface/hub")] {
            XCTAssertEqual(HuggingFaceCache.hubDirectory(environment: environment).path, expected)
            environment[key] = nil
        }
        XCTAssertEqual(HuggingFaceCache.hubDirectory(environment: [:]).path,
                       URL.homeDirectory.appending(path: ".cache/huggingface/hub").path)
    }

    func testCacheVerifiesRequiredFilesAndKeepsSharedBlobsOnRemoval() async throws {
        guard NativeModel.supportsMLX else { throw XCTSkip("Requires Apple MLX support") }
        let fm = FileManager.default
        let root = try folder(fm.temporaryDirectory, UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = try folder(root, "hub")
        let repo = try folder(hub, "models--example--tiny")
        let blobs = try folder(repo, "blobs")
        let revision = String(repeating: "a", count: 40)
        let snapshot = try folder(repo, "snapshots/" + revision)
        let other = try folder(repo, "snapshots/" + String(repeating: "b", count: 40))
        let files = [CatalogModel.File("config.json", 2, checksum: .gitBlob("9e26dfeeb6e641a33dae4961196235bdb965b21b")),
                     .init("tokenizer.json", 2, checksum: .gitBlob("9e26dfeeb6e641a33dae4961196235bdb965b21b")),
                     .init("model.safetensors", 3, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
                     .init("1_Pooling/config.json", 2, checksum: .gitBlob("9e26dfeeb6e641a33dae4961196235bdb965b21b"))]
        let model = CatalogModel(id: "qwen25-05b-mlx", name: "Test snapshot", categories: [.text], variant: "",
                                 purpose: "", repository: "example/tiny", revision: revision, files: files,
                                 estimatedAt4K: nil, estimatedAt8K: nil)
        let blob = blobs.appending(path: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let blobLink = "../../blobs/" + blob.lastPathComponent
        let weight = snapshot.appending(path: "model.safetensors")
        for directory in [snapshot, other] {
            _ = try folder(directory, "1_Pooling")
            for name in ["config.json", "tokenizer.json", "1_Pooling/config.json"] {
                try Data("{}".utf8).write(to: directory.appending(path: name))
            }
            try fm.createSymbolicLink(atPath: directory.appending(path: "model.safetensors").path,
                                      withDestinationPath: blobLink)
        }
        let validWeights = Data("abc".utf8)
        func lookup() async throws -> LocalModel? {
            try await HuggingFaceCache.verifiedModel(model, hub: hub, modelsFolder: nil)
        }

        var hit = try await lookup()
        XCTAssertNil(hit, "Dangling weight links must miss")
        try Data("xyz".utf8).write(to: blob)
        hit = try await lookup()
        XCTAssertNil(hit, "Same-size corruption must miss")
        try validWeights.write(to: blob)
        let nested = snapshot.appending(path: "1_Pooling/config.json")
        try fm.removeItem(at: nested)
        hit = try await lookup()
        XCTAssertNil(hit, "Only the other revision has a complete manifest")
        try Data("[]".utf8).write(to: nested)
        hit = try await lookup()
        XCTAssertNil(hit, "A same-size Git blob with the wrong hash must miss")
        try Data("{}".utf8).write(to: nested)
        let outside = root.appending(path: "outside")
        try validWeights.write(to: outside)
        try fm.removeItem(at: weight)
        try fm.createSymbolicLink(at: weight, withDestinationURL: outside)
        hit = try await lookup()
        XCTAssertNil(hit, "A link to another location must miss even if the bytes match")
        try fm.removeItem(at: weight)
        try fm.createSymbolicLink(atPath: weight.path, withDestinationPath: blobLink)
        hit = try await lookup()
        XCTAssertEqual(hit?.file.path, snapshot.resolvingSymlinksInPath().path)

        // Current Hub clients add a second symlink from the repo blob to a shared Xet object.
        let xetHash = String(repeating: "c", count: 64)
        let shard = try folder(hub, "blobs/cc")
        let sharedBlob = shard.appending(path: xetHash)
        try fm.moveItem(at: blob, to: sharedBlob)
        try fm.createSymbolicLink(atPath: blob.path, withDestinationPath: "../../blobs/cc/" + xetHash)
        hit = try await lookup()
        XCTAssertNil(hit, "An unmarked top-level blobs directory is not a shared store")
        try Data("1\n".utf8).write(to: hub.appending(path: "blobs/.huggingface-shared-blobs"))
        hit = try await lookup()
        XCTAssertNotNil(hit)
        try fm.removeItem(at: sharedBlob)
        try fm.createSymbolicLink(at: sharedBlob, withDestinationURL: outside)
        hit = try await lookup()
        XCTAssertNil(hit, "A shared blob that resolves outside the cache must miss")
        try fm.removeItem(at: sharedBlob)
        try validWeights.write(to: sharedBlob)
        hit = try await lookup()

        for selected in [repo, hub, root] {
            let selectedHit = try await HuggingFaceCache.verifiedModel(model, hub: root.appending(path: "empty"),
                                                                      modelsFolder: selected)
            XCTAssertEqual(selectedHit?.file.path, hit?.file.path)
        }
        let downloadRoot = root.appending(path: "Downloads", directoryHint: .isDirectory)
        func launch() -> LoopState {
            LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                      defaultModelDirectory: downloadRoot, hubCacheDirectory: hub, findHubCLI: { nil })
        }
        let state = launch()
        XCTAssertFalse(state.saveDownloadsToHub)
        state.addModels([snapshot])
        let imported = try XCTUnwrap(state.models.first)
        state.install(model)
        XCTAssertEqual(state.downloads[model.id], .checkingCache)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(state.downloads[model.id])
        XCTAssertEqual(state.models.count, 1)
        XCTAssertEqual(state.selectedID, imported.id)
        let relaunched = launch()
        let shared = try XCTUnwrap(relaunched.models.first)
        XCTAssertEqual(shared.alias, imported.alias)
        XCTAssertFalse(shared.isManaged)
        XCTAssertTrue(relaunched.isInstalled(model))
        XCTAssertThrowsError(try ModelDownloads.trash(shared, managedRoots: [snapshot.deletingLastPathComponent()]))
        relaunched.setSaveDownloadsToHub(true)
        XCTAssertTrue(launch().saveDownloadsToHub)
        XCTAssertEqual(relaunched.models.first?.file, shared.file)
        XCTAssertEqual(relaunched.selectedID, shared.id)
        try fm.removeItem(at: nested)
        await relaunched.refreshModelLibrary()
        XCTAssertFalse(relaunched.isInstalled(model))
        XCTAssertTrue(relaunched.unavailableLabel(for: shared).contains("Download"))
        relaunched.install(model)
        while relaunched.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        guard case .offerModelFolder = relaunched.downloads[model.id] else { return XCTFail("Missing CLI should offer a choice") }
        XCTAssertFalse(fm.fileExists(atPath: downloadRoot.path))
        try Data("{}".utf8).write(to: nested)
        relaunched.install(model)
        while relaunched.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(relaunched.models.map(\.alias), [shared.alias])
        XCTAssertNil(relaunched.downloads[model.id])
        relaunched.remove(shared)
        XCTAssertFalse(relaunched.isInstalled(model))
        XCTAssertEqual(try Data(contentsOf: weight), validWeights)
        XCTAssertEqual(try Data(contentsOf: other.appending(path: "model.safetensors")), validWeights)
        XCTAssertFalse(fm.fileExists(atPath: downloadRoot.path))

        relaunched.install(model)
        relaunched.cancelDownload()
        while relaunched.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(relaunched.isInstalled(model))
        XCTAssertNil(relaunched.downloads[model.id])
        relaunched.install(model)
        while relaunched.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(relaunched.isInstalled(model))
        XCTAssertEqual(defaults.stringArray(forKey: "models.hiddenReferences"), [])
    }

    func testHubDownloadCanBeCancelledAfterTheChildStarts() async throws {
        let fm = FileManager.default
        let root = try folder(fm.temporaryDirectory, UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let hub = try folder(root, "Hub with spaces")
        let marker = root.appending(path: "started")
        let cli = root.appending(path: "hf")
        try "#!/bin/sh\ntouch \"${0%/*}/started\"\nexec /bin/sleep 60\n".write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let model = try XCTUnwrap(CatalogModel.all.first)
        let task = Task { try await HuggingFaceCache.download(model, hub: hub, executable: cli) }
        defer { task.cancel() }
        for _ in 0..<250 {
            if fm.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(fm.fileExists(atPath: marker.path))
        let cancelled = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled download was accepted") }
        catch is CancellationError {}
        XCTAssertLessThan(cancelled.duration(to: .now), .seconds(5))
    }

    func testFolderDiscoverySkipsUnverifiedHubDownloadsAcrossLaunches() async throws {
        let fm = FileManager.default
        let root = try folder(fm.temporaryDirectory, UUID().uuidString)
        let hub = try folder(root, "Shared cache")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? fm.removeItem(at: root) }
        func launch() -> LoopState {
            LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                      defaultModelDirectory: hub, hubCacheDirectory: hub, findHubCLI: { nil })
        }
        let state = launch()
        let model = try XCTUnwrap(state.recommended.first)
        state.setSaveDownloadsToHub(true)
        state.install(model)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        let snapshot = HuggingFaceCache.snapshotDirectory(model, hub: hub)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try fixture(snapshot)
        let restored = launch()
        await restored.refreshModelLibrary()
        XCTAssertTrue(restored.models.isEmpty, "Folder discovery must not register an unverified partial download")
        XCTAssertFalse(restored.isInstalled(model))
    }

    func testDisconnectedHubOffersOneTimeFolderChoice() async throws {
        let fm = FileManager.default
        let root = try folder(fm.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? fm.removeItem(at: root) }
        let hub = URL(filePath: "/Volumes/" + UUID().uuidString + "/Hub cache")
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: root, hubCacheDirectory: hub, findHubCLI: { URL(filePath: "/usr/bin/false") })
        let external = try folder(root, "External")
        try state.setModelDirectory(external)
        await state.refreshModelLibrary()
        try fm.removeItem(at: external)
        await state.retryModelDirectory()
        state.setSaveDownloadsToHub(true)
        let model = try XCTUnwrap(state.recommended.first)
        state.install(model)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        guard case .offerModelFolder(let reason, _) = state.downloads[model.id] else { return XCTFail("Expected a choice") }
        XCTAssertTrue(reason.contains("drive"))
        XCTAssertFalse(fm.fileExists(atPath: hub.path))
        state.useModelFolder(for: model)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state.downloads[model.id], state.modelDirectoryIssue.map { .failed($0) })
        XCTAssertFalse(fm.fileExists(atPath: external.path))
        XCTAssertTrue(state.saveDownloadsToHub)
        XCTAssertTrue(state.models.isEmpty)
    }

    func testLiveSharedDownloadLeavesSnapshotForOfflineClient() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LIT_LOOP_TEST_SHARED_HUB_ROOT"], let python = env["LIT_LOOP_TEST_HUB_PYTHON"] else {
            throw XCTSkip("Provide a temporary test directory and a Python with huggingface_hub for the cross-client download test.")
        }
        do {
            try await exerciseSharedDownload(at: URL(filePath: path), python: URL(filePath: python))
        } catch {
            XCTFail("Shared download verification failed: \(error)")
        }
    }

    private func exerciseSharedDownload(at directory: URL, python: URL) async throws {
        let root = try folder(directory, UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = root.appending(path: "Hub cache with spaces")
        let local = root.appending(path: "Lit Loop downloads")
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: local, hubCacheDirectory: hub)
        state.setSaveDownloadsToHub(true)
        let repo = "mlx-community/SmolLM2-135M-Instruct-8bit"
        let revision = "0f0d9b8218915bc34d401e1a340b8c049d300d5e"
        // Simulate an interrupted or selective Hub download. Lit Loop fetches the missing files.
        let seed = """
        from huggingface_hub import hf_hub_download
        import sys
        repo, rev, hub = sys.argv[1:]
        print(hf_hub_download(repo, "config.json", revision=rev, cache_dir=hub))
        """
        func runPython(_ script: String, _ arguments: [String]) async throws -> String {
            try await Task.detached {
                let output = root.appending(path: "client-output.txt")
                let log = try LoopPaths.openLog(output)
                defer { try? log.close() }
                var environment = ProcessInfo.processInfo.environment
                environment["HF_HOME"] = root.appending(path: "Python client home").path
                environment["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
                let status = try RuntimeCommand.run(python, ["-c", script] + arguments, log: log, timeout: 120,
                                                    environment: environment)
                let text = try String(contentsOf: output, encoding: .utf8)
                guard status == 0 else { throw LoopError("Python exited with status \(status). " + String(text.suffix(2000))) }
                return text
            }.value
        }
        _ = try await runPython(seed, [repo, revision, hub.path])
        let snapshot = hub.appending(path: "models--mlx-community--SmolLM2-135M-Instruct-8bit/snapshots/" + revision)
        let config = snapshot.appending(path: "config.json").resolvingSymlinksInPath()
        let configInode = try XCTUnwrap(ModelDirectory.fileNumber(config))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.appending(path: "model.safetensors").path))
        try await state.downloadFromLink("https://huggingface.co/" + repo + "/tree/" + revision)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(100)) }
        let entry = try XCTUnwrap(state.linkedDownload)
        XCTAssertNil(state.downloads[entry.id])
        let installed = try XCTUnwrap(state.models.first)
        XCTAssertTrue(installed.isSharedSnapshot && !installed.isManaged)
        XCTAssertEqual(installed.file.lastPathComponent, revision)
        XCTAssertEqual(ModelDirectory.fileNumber(installed.file.appending(path: "config.json").resolvingSymlinksInPath()), configInode)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.file.appending(path: "README.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        let script = """
        import os, sys
        os.environ["HF_HUB_OFFLINE"] = "1"
        from pathlib import Path
        from huggingface_hub import snapshot_download
        repo, revision, cache, expected, mode, *required = sys.argv[1:]
        path = Path(snapshot_download(repo, revision=revision, cache_dir=cache,
                                      allow_patterns=required, local_files_only=True))
        assert path.samefile(expected)
        if mode == "load":
            import mlx.core as mx
            from mlx_lm import load
            model, tokenizer = load(str(path))
            ids = tokenizer.encode("Hello")
            logits = model(mx.array([ids]))
            mx.eval(logits)
            assert logits.shape[1] == len(ids)
            print("MLX forward pass complete")
        print("Offline snapshot:", path.name)
        """
        func checkOtherClient() async throws {
            let load = ProcessInfo.processInfo.environment["LIT_LOOP_TEST_MLX_PYTHON_LOAD"] == "1"
            let args = [repo, revision, hub.path, installed.file.path, load ? "load" : "resolve"] + entry.files.map(\.name)
            let output = try await runPython(script, args)
            XCTAssertTrue(output.contains("Offline snapshot: " + revision), output)
            if load {
                XCTAssertTrue(output.contains("MLX forward pass complete"), output)
            }
        }
        try await checkOtherClient()
        state.remove(installed)
        XCTAssertTrue(state.models.isEmpty)
        try await checkOtherClient()
    }

    func testPinnedHuggingFaceLinkReusesRealCacheAcrossLaunches() async throws {
        guard let hubPath = ProcessInfo.processInfo.environment["LIT_LOOP_TEST_CACHED_MODEL_HUB"] else {
            throw XCTSkip("Provide a Hub cache containing the pinned Qwen2.5 0.5B snapshot.")
        }
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let hub = URL(filePath: hubPath, directoryHint: .isDirectory)
        let destination = root.appending(path: "Unused", directoryHint: .isDirectory)
        func launch() -> LoopState {
            LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                      defaultModelDirectory: destination, hubCacheDirectory: hub)
        }
        let state = launch()
        let external = try folder(root, "External")
        try state.setModelDirectory(external)
        await state.refreshModelLibrary()
        try FileManager.default.removeItem(at: external)
        await state.retryModelDirectory()
        XCTAssertNotNil(state.modelDirectoryIssue)
        let entry = try XCTUnwrap(CatalogModel.all.first { $0.id == "qwen25-05b-mlx" })
        let url = entry.repositoryURL.appending(path: "tree/" + entry.revision)
        try await state.downloadFromLink(url.absoluteString)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(state.downloads[entry.id])
        let restored = launch()
        let shared = try XCTUnwrap(restored.models.first)
        XCTAssertEqual(shared.file.lastPathComponent, entry.revision)
        XCTAssertTrue(shared.isAvailable)
        XCTAssertFalse(shared.isManaged)
        XCTAssertEqual(shared.catalogID, entry.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: external.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testLiveHuggingFaceLinkInstallsAndRecovers() async throws {
        guard let url = ProcessInfo.processInfo.environment["LIT_LOOP_TEST_HUB_LINK"] else {
            throw XCTSkip("Set LIT_LOOP_TEST_HUB_LINK to test a public MLX snapshot")
        }
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: root, hubCacheDirectory: root.appending(path: "isolated-hub"))
        let selected = state.selectedID
        do {
            try await state.downloadFromLink("invalid link")
            XCTFail("Invalid link started a download")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Paste a Hugging Face model page"))
            XCTAssertNil(state.downloadingID)
        }
        try await state.downloadFromLink(url)
        let entry = try XCTUnwrap(state.linkedDownload)
        XCTAssertEqual(state.downloadingID, entry.id)
        while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(200)) }
        if case .failed(let message) = state.downloads[entry.id] { XCTFail(message); return }
        let installed = try XCTUnwrap(state.mlxModels.first { $0.catalogID == entry.id })
        XCTAssertEqual(installed.libraryName, entry.repository)
        XCTAssertTrue(installed.isManaged && installed.isAvailable)
        XCTAssertEqual(state.selectedID, selected)
        do {
            try await state.downloadFromLink(url)
            XCTFail("Duplicate download started")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("already installed"))
            XCTAssertNil(state.downloadingID)
        }
        let owner = try XCTUnwrap(defaults.string(forKey: "models.owner").flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(ModelDownloads.recovered(in: [root], owner: owner, registered: []).first?.id, installed.id)
    }

    private func folder(_ parent: URL, _ name: String) throws -> URL {
        let directory = parent.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func fixture(_ directory: URL, type: String = "qwen2") throws {
        try JSONSerialization.data(withJSONObject: ["model_type": type]).write(to: directory.appending(path: "config.json"))
        for name in ["tokenizer.json", "model.safetensors", "preprocessor_config.json"] {
            try Data().write(to: directory.appending(path: name))
        }
    }

    func testDetailsReadSnapshotMetadataWithoutCountingUnrelatedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let snapshot = try folder(root, "snapshot")
        defer { try? FileManager.default.removeItem(at: root) }
        let config: [String: Any] = ["model_type": "qwen2_5_vl", "text_config": ["max_position_embeddings": 32768],
                                     "quantization": ["bits": 4]]
        try JSONSerialization.data(withJSONObject: config).write(to: snapshot.appending(path: "config.json"))
        let blob = root.appending(path: "blob")
        try Data(repeating: 1, count: 128).write(to: blob)
        try FileManager.default.createSymbolicLink(at: snapshot.appending(path: "model.safetensors"), withDestinationURL: blob)
        let details = ModelFileMetadata.read(snapshot)
        XCTAssertEqual(details.architecture, "qwen2_5_vl")
        XCTAssertEqual(details.context, 32768)
        XCTAssertEqual(details.bits, 4)
        XCTAssertEqual(details.weightBytes, 128)
        XCTAssertEqual(NativeModel.mlxContextLimit(declared: details.context), 8192)
        try FileManager.default.removeItem(at: blob)
        XCTAssertNil(ModelFileMetadata.read(snapshot).weightBytes)
    }

    func testPickerRefreshesWhenModelFolderDisappears() async throws {
        guard NativeModel.supportsMLX, let client = ProcessInfo.processInfo.environment["LIT_LOOP_CODEX_CLIENT"] else {
            throw XCTSkip("Requires MLX and the installed Codex client")
        }
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let models = try folder(root, "models")
        let first = try folder(models, "First")
        let second = try folder(models, "Second")
        try fixture(first)
        try fixture(second)
        try Data().write(to: root.appending(path: "config.toml"))
        try Data(#"{"OPENAI_API_KEY":"fixture-only"}"#.utf8).write(to: root.appending(path: "auth.json"))
        try CodexIntegration.writeCatalog(alias: "cloud", name: "Cloud", context: 4096, to: root.appending(path: "models_cache.json"))
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: models)
        state.addModels([first])
        let a = try XCTUnwrap(state.selectedModel)
        await state.setCodexConnection(true)
        addTeardownBlock { @MainActor in await state.setCodexConnection(false) }
        XCTAssertTrue(state.linked, state.notice ?? "")
        state.addModels([second])
        let b = try XCTUnwrap(state.selectedModel)
        await state.menuOpened()
        func ids() throws -> [String] {
            let rpc = try CodexRPC(executable: URL(filePath: client), home: root)
            defer { rpc.close() }
            return try rpc.modelIDs()
        }
        XCTAssertTrue(try ids().contains(b.alias))
        try FileManager.default.removeItem(at: first)
        await state.refreshModelLibrary()
        await state.menuOpened()
        XCTAssertFalse(try ids().contains(a.alias))
        XCTAssertEqual(state.codexStatus(for: b), "Available on demand")
        await state.setCodexConnection(false)
        XCTAssertFalse(state.linked)
    }

    func testBuildFourLibraryUpgradePreservesOwnershipSelectionPortAndAliases() async throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        // Build 4 used independent UUIDs for its database record and the on-disk folder.
        let legacyRoot = try folder(root, "Application Support/Lit Local Loop/Models")
        let managed = try folder(legacyRoot, UUID().uuidString)
        let external = try folder(root, "User-owned model")
        try fixture(managed)
        try fixture(external)
        let managedID = UUID(), importedID = UUID()
        let v111: [[String: String]] = [
            ["id": managedID.uuidString, "file": managed.absoluteString, "catalogID": "qwen25-05b-mlx"],
            ["id": importedID.uuidString, "file": external.absoluteString]
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: v111), forKey: "models")
        defaults.set(managedID.uuidString, forKey: "selectedModel")
        defaults.set(19204, forKey: "port")
        let integration = CodexIntegration(support: root.appending(path: "support"), codexHome: root)
        func launch() -> LoopState {
            LoopState(defaults: defaults, integration: integration, defaultModelDirectory: legacyRoot)
        }
        let state = launch()
        XCTAssertEqual(state.modelDirectory, legacyRoot)
        XCTAssertNil(state.modelDirectoryIssue)
        await state.refreshModelLibrary()
        XCTAssertEqual(state.models.count, 2)
        XCTAssertEqual(state.port, 19204)
        XCTAssertEqual(state.selectedID, managedID)
        let saved = try XCTUnwrap(state.selectedModel)
        XCTAssertTrue(saved.isManaged)
        XCTAssertTrue(saved.isAvailable)
        XCTAssertEqual(saved.file.resolvingSymlinksInPath(), managed.resolvingSymlinksInPath())
        XCTAssertEqual(saved.alias, "lit-loop-" + managedID.uuidString.lowercased())
        let after = launch()
        XCTAssertEqual(after.selectedModel?.alias, saved.alias)
        XCTAssertEqual(after.port, 19204)
        let record = try XCTUnwrap(after.models.first { $0.id == importedID })
        XCTAssertFalse(record.isManaged)
        XCTAssertEqual(record.alias, "lit-loop-" + importedID.uuidString.lowercased())
        after.remove(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.appending(path: "model.safetensors").path))
        XCTAssertEqual(after.models.map(\.id), [managedID])
    }

    func testFolderSelectionDiscoveryAndReferenceRemoval() async throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let defaultsID = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsID))
        defer {
            defaults.removePersistentDomain(forName: defaultsID)
            try? FileManager.default.removeItem(at: root)
        }
        let first = try folder(root, "Models")
        let second = try folder(root, "Other")
        let imported = try folder(first, "My MLX Model")
        let snapshot = try folder(first, "models--example--whisper/snapshots/abc1234")
        try fixture(imported)
        try fixture(snapshot, type: "whisper")
        try fixture(folder(first, ".download-" + UUID().uuidString))
        let integration = CodexIntegration(support: root.appending(path: "support"), codexHome: root)
        let state = LoopState(defaults: defaults, integration: integration)
        try state.setModelDirectory(first)
        await state.refreshModelLibrary()
        XCTAssertEqual(state.mlxModels.count, 2)
        let ordinary = try XCTUnwrap(state.mlxModels.first { $0.name == "My MLX Model" })
        let speech = try XCTUnwrap(state.mlxModels.first { $0.kind == .audio })
        XCTAssertTrue(speech.libraryName.contains("example/whisper"))
        XCTAssertFalse(ordinary.isManaged)
        state.remove(ordinary)
        await state.refreshModelLibrary()
        XCTAssertEqual(state.mlxModels.map(\.id), [speech.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: imported.path))
        try state.setModelDirectory(second)
        await state.refreshModelLibrary()
        XCTAssertTrue(speech.isAvailable)
        XCTAssertEqual(state.mlxModels.map(\.alias), [speech.alias])
        let restored = LoopState(defaults: defaults, integration: integration)
        try restored.setModelDirectory(first)
        await restored.refreshModelLibrary()
        XCTAssertEqual(restored.mlxModels.map(\.alias), [speech.alias])
    }

    func testRestoreDefaultModelDirectoryPreservesLibraryAcrossLaunches() async throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let defaultFolder = root.appending(path: "Default/Models", directoryHint: .isDirectory)
        let custom = try folder(root, "Custom")
        let imported = try folder(custom, "My Model")
        try fixture(imported)
        func launch() -> LoopState {
            LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                      defaultModelDirectory: defaultFolder)
        }
        let state = launch()
        XCTAssertFalse(state.canRestoreDefaultModelDirectory)
        try state.setModelDirectory(custom)
        await state.refreshModelLibrary()
        XCTAssertTrue(state.canRestoreDefaultModelDirectory)
        let id = try XCTUnwrap(state.models.first?.id)

        try state.setModelDirectory(state.defaultModelDirectory)
        XCTAssertEqual(state.modelDirectory, defaultFolder)
        XCTAssertFalse(state.canRestoreDefaultModelDirectory)
        await state.refreshModelLibrary()
        let relaunched = launch()
        await relaunched.refreshModelLibrary()
        XCTAssertEqual(relaunched.modelDirectory, defaultFolder)
        XCTAssertFalse(relaunched.canRestoreDefaultModelDirectory)
        XCTAssertNil(relaunched.modelDirectoryIssue)
        XCTAssertTrue(relaunched.managedModelRoots.map { $0.resolvingSymlinksInPath() }
            .contains(ModelDirectory.managedRoot(in: custom, defaultRoot: defaultFolder).resolvingSymlinksInPath()))
        let saved = try XCTUnwrap(relaunched.models.first { $0.id == id })
        XCTAssertEqual(saved.file.resolvingSymlinksInPath(), imported.resolvingSymlinksInPath())
        XCTAssertTrue(saved.isAvailable)
    }

    func testUnavailableFolderCannotBecomeAnEmptyReplacement() async throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let defaultsID = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsID))
        defer {
            defaults.removePersistentDomain(forName: defaultsID)
            try? FileManager.default.removeItem(at: root)
        }
        let first = try folder(root, "External")
        let defaultFolder = root.appending(path: "Default", directoryHint: .isDirectory)
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: defaultFolder, hubCacheDirectory: root.appending(path: "isolated-hub"))
        try state.setModelDirectory(first)
        await state.refreshModelLibrary()
        try FileManager.default.removeItem(at: first)
        await state.retryModelDirectory()
        XCTAssertNotNil(state.modelDirectoryIssue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        if let model = state.recommended.first {
            XCTAssertTrue(state.mayInstall(model))
            state.install(model)
            while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(state.downloads[model.id], state.modelDirectoryIssue.map { .failed($0) })
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        }
        XCTAssertTrue(state.canRestoreDefaultModelDirectory)
        try state.setModelDirectory(defaultFolder)
        XCTAssertFalse(state.canRestoreDefaultModelDirectory)
        XCTAssertEqual(state.modelDirectory, defaultFolder)
        XCTAssertNil(state.modelDirectoryIssue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        let replacement = try folder(root, "Replacement")
        try state.setModelDirectory(replacement)
        await state.refreshModelLibrary()
        XCTAssertNil(state.modelDirectoryIssue)
        XCTAssertEqual(state.modelDirectory.resolvingSymlinksInPath(), replacement.resolvingSymlinksInPath())
    }

    func testRecoverCommittedInstallAndRejectIncompleteSnapshots() throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let modelID = UUID(), owner = UUID()
        let directory = try folder(root, modelID.uuidString)
        try fixture(directory)
        let receipt = ModelDownloads.Receipt(owner: owner, id: modelID, catalogID: "qwen25-05b-mlx")
        try JSONEncoder().encode(receipt).write(to: directory.appending(path: ".lit-local-loop-install.json"))
        let recovered = ModelDownloads.recovered(in: [root], owner: owner, registered: [])
        XCTAssertEqual(recovered.map(\.id), [modelID])
        XCTAssertEqual(recovered.first?.isManaged, true)
        XCTAssertTrue(ModelDownloads.recovered(in: [root], owner: UUID(), registered: []).isEmpty)
        XCTAssertTrue(ModelDownloads.recovered(in: [root], owner: owner, registered: [directory.resolvingSymlinksInPath()]).isEmpty)
        let index = ["weight_map": ["layer.weight": "missing-shard.safetensors"]]
        try JSONSerialization.data(withJSONObject: index).write(to: directory.appending(path: "model.safetensors.index.json"))
        XCTAssertTrue(ModelDiscovery.scan(root).isEmpty)
    }

    func testUnsupportedMultimodalFoldersAreRejectedDuringImportAndDiscovery() throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = try folder(root, "Text")
        try fixture(text)
        for key in ["vision_config", "audio_config"] {
            let unsupported = try folder(root, key)
            try fixture(unsupported)
            let config: [String: Any] = ["model_type": "unrelated", key: ["feature_size": 12]]
            try JSONSerialization.data(withJSONObject: config).write(to: unsupported.appending(path: "config.json"))
            XCTAssertThrowsError(try LocalModel(file: unsupported)) { error in
                XCTAssertTrue(error.localizedDescription.contains("unrelated"))
            }
        }
        let wrongSize = try folder(root, "Other Qwen VL")
        try fixture(wrongSize, type: "qwen2_5_vl")
        XCTAssertThrowsError(try LocalModel(file: wrongSize))
        let otherLlama = try folder(root, "Other Llama vision")
        try fixture(otherLlama, type: "mllama")
        XCTAssertThrowsError(try LocalModel(file: otherLlama)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Llama 3.2 Vision 11B Instruct 4-bit"))
        }
        XCTAssertEqual(ModelDiscovery.scan(root).map(\.name), ["Text"])
    }

    func testSpecialistModelsAreDownloadableWithoutChangingTheChatSelection() throws {
        guard NativeModel.supportsMLX else { throw XCTSkip("Requires Apple MLX support") }
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: root)
        let selection = state.selectedID
        for (category, type, kind) in [(CatalogModel.Category.embedding, "embedding_gemma2", MLXModelKind.embedding),
                                      (.decision, "qwen3_5", .decision)] {
            let entry = try XCTUnwrap(state.recommended.first { $0.categories.contains(category) })
            XCTAssertEqual(entry.kind, kind)
            XCTAssertTrue(state.mayInstall(entry))
            XCTAssertTrue(entry.files.contains { $0.name.hasSuffix(".safetensors") })
            let directory = try folder(root, entry.id)
            try fixture(directory, type: type)
            if kind == .decision {
                try Data("{}".utf8).write(to: directory.appending(path: "joint_head_config.json"))
                XCTAssertThrowsError(try LocalModel(file: directory))
                try Data().write(to: directory.appending(path: "joint_head.safetensors"))
            }
            state.addModels([directory])
            let local = try XCTUnwrap(state.models.last)
            XCTAssertEqual(local.kind, kind)
            XCTAssertEqual(local.categories, [category])
            XCTAssertFalse(local.kind.supportsChat)
            state.select(local)
            XCTAssertEqual(state.selectedID, selection)
        }
    }

    func testLiveSpecialistDownloads() async throws {
        guard ProcessInfo.processInfo.environment["LIT_LOOP_TEST_SPECIALIST_DOWNLOADS"] == "1" else {
            throw XCTSkip("Opt in to download both complete Hugging Face releases into a temporary library.")
        }
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "support"), codexHome: root),
                              defaultModelDirectory: root, hubCacheDirectory: root.appending(path: "isolated-hub"))
        let selection = state.selectedID
        for category in [CatalogModel.Category.embedding, .decision] {
            let entry = try XCTUnwrap(state.recommended.first { $0.categories.contains(category) })
            state.install(entry)
            XCTAssertEqual(state.downloadingID, entry.id)
            while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(200)) }
            if case .failed(let message) = state.downloads[entry.id] { XCTFail(message); return }
            let installed = try XCTUnwrap(state.mlxModels.first { $0.catalogID == entry.id })
            XCTAssertTrue(installed.isAvailable)
            XCTAssertTrue(installed.isManaged)
            XCTAssertEqual(installed.kind, entry.kind)
            XCTAssertEqual(state.selectedID, selection)
            for file in entry.files {
                let values = try installed.file.appending(path: file.name).resourceValues(forKeys: [.fileSizeKey])
                XCTAssertEqual(values.fileSize, Int(file.bytes), file.name)
            }
            // Release the weights before downloading the next model.
            guard installed.isManaged, installed.file.deletingLastPathComponent().path == root.path else {
                XCTFail("Refusing to remove files outside the temporary download library"); return
            }
            try FileManager.default.removeItem(at: installed.file)
        }
    }

    func testSharedFolderCannotDonateUnrelatedPartialDownloadsOrManagedModels() throws {
        let root = try folder(FileManager.default.temporaryDirectory, UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owned = try folder(root, ".lit-local-loop")
        let partial = try folder(owned, ".download-" + UUID().uuidString)
        XCTAssertTrue(ModelStorage.interrupted(in: owned, requireMarker: true).isEmpty)
        try Data().write(to: partial.appending(path: ".lit-local-loop-download"))
        XCTAssertEqual(ModelStorage.interrupted(in: owned, requireMarker: true).map(\.lastPathComponent), [partial.lastPathComponent])
        let other = try folder(root, UUID().uuidString)
        try fixture(other)
        let imported = try LocalModel(file: other)
        XCTAssertThrowsError(try ModelDownloads.trash(imported, managedRoots: [root]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }
}
