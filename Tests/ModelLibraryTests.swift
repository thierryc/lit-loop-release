import Foundation
import XCTest
@testable import Lit_Loop

@MainActor
final class ModelLibraryTests: XCTestCase {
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
        metadata["tags"] = ["gguf"]
        XCTAssertThrowsError(try resolve())
        metadata["tags"] = ["mlx"]
        metadata["siblings"] = []
        XCTAssertThrowsError(try resolve())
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
                              defaultModelDirectory: root)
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
                              defaultModelDirectory: defaultFolder)
        try state.setModelDirectory(first)
        await state.refreshModelLibrary()
        try FileManager.default.removeItem(at: first)
        await state.retryModelDirectory()
        XCTAssertNotNil(state.modelDirectoryIssue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(state.mayInstall(try XCTUnwrap(CatalogModel.all.first)))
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
                              defaultModelDirectory: root)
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
