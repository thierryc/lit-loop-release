import CryptoKit
import Foundation

enum MLXModelKind: String, Codable, Sendable {
    case text, vision, audio, embedding, decision

    var supportsChat: Bool { self == .text || self == .vision }
    var usesExternalRuntime: Bool { self == .embedding || self == .decision }

    static func detect(folder: URL, configurationData: Data? = nil) throws -> Self {
        let data = try configurationData ?? Data(contentsOf: folder.appending(path: "config.json"))
        guard let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw LoopError("The model’s config.json must contain a JSON object.")
        }
        let type = config["model_type"] as? String ?? ""
        if type == "embedding_gemma2" { return .embedding }
        if type == "qwen3_5", FileManager.default.fileExists(atPath: folder.appending(path: "joint_head_config.json").path) {
            let weights = folder.appending(path: "joint_head.safetensors")
            guard (try? weights.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw LoopError("This decision model is missing its joint head weights.")
            }
            return .decision
        }
        if type == "whisper" { return .audio }
        if type == "mllama" {
            try validateLlamaVision(folder: folder, configurationData: data)
            return .vision
        }
        if type == "qwen2_5_vl" {
            let files = CatalogModel.all.first { $0.id == "qwen25-vl-3b-mlx" }?.files ?? []
            for name in ["config.json", "preprocessor_config.json"] {
                let contents = name == "config.json" ? data : try Data(contentsOf: folder.appending(path: name))
                let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
                guard files.contains(where: { $0.name == name && $0.checksum == .sha256(digest) }) else {
                    throw LoopError("This vision configuration is not supported. Choose Qwen2.5 VL 3B from Models.")
                }
            }
            return .vision
        }
        let metadata = ["audio_config", "vision_config", "vision_tower", "mm_vision_tower", "speech_config"]
        let multimodal = metadata.contains { key in config[key] != nil && !(config[key] is NSNull) }
        let architecture = (config["architectures"] as? [String] ?? []).joined(separator: " ").lowercased()
        if multimodal || ["audio", "vision", "llava", "vlfor"].contains(where: architecture.contains) {
            let name = type.isEmpty ? "multimodal" : type
            throw LoopError("Unsupported model architecture “" + name + "”. Choose a supported model from Discover.")
        }
        return .text
    }

    private static func validateLlamaVision(folder: URL, configurationData: Data) throws {
        let supported = "Choose the Llama 3.2 Vision 11B Instruct 4-bit checkpoint from Discover."
        for file in CatalogModel.llamaVision.files {
            let url = folder.appending(path: file.name).resolvingSymlinksInPath()
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, FileManager.default.isReadableFile(atPath: url.path) else {
                throw LoopError("Incomplete Llama vision snapshot. Missing \(file.name). \(supported)")
            }
            guard values?.fileSize.map(Int64.init) == file.bytes else {
                throw LoopError("Llama vision snapshot has an unexpected size for \(file.name). \(supported)")
            }
            // Downloads verify weight hashes. Imports check shard sizes without rereading 6 GB on each load.
            guard !file.name.hasSuffix(".safetensors") else { continue }
            var digest = ArtifactDigest(file.checksum, bytes: file.bytes)
            digest.update(file.name == "config.json" ? configurationData : try Data(contentsOf: url, options: .mappedIfSafe))
            guard digest.matches() else {
                throw LoopError("Unsupported Llama vision snapshot file \(file.name). \(supported)")
            }
        }
    }
}

/// Bookmarks remember directory identity across renames. Never create a missing custom
/// directory from its old path: its external volume might currently be unmounted.
struct ModelDirectory: Codable, Equatable, Sendable {
    let url: URL
    private let bookmark: Data
    let volume: String?
    private let inode: UInt64?

    init(_ folder: URL) throws {
        let folder = folder.resolvingSymlinksInPath().standardizedFileURL
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey])
        guard values.isDirectory == true, FileManager.default.isWritableFile(atPath: folder.path) else {
            throw LoopError("Choose a writable models folder.")
        }
        self.url = folder
        self.bookmark = try folder.bookmarkData()
        self.volume = values.volumeUUIDString
        self.inode = Self.fileNumber(folder)
    }

    static func fileNumber(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func resolve() throws -> URL {
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
        let values = try resolved.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey])
        guard values.isDirectory == true, volume == nil || values.volumeUUIDString == volume,
              inode == nil || Self.fileNumber(resolved) == inode,
              FileManager.default.isWritableFile(atPath: resolved.path) else {
            throw LoopError("The selected models folder is unavailable.")
        }
        return resolved.standardizedFileURL
    }

    static func managedRoot(in directory: URL, defaultRoot: URL = ModelDownloads.root) -> URL {
        directory.standardizedFileURL == defaultRoot.standardizedFileURL
            ? defaultRoot : directory.appending(path: ".lit-local-loop", directoryHint: .isDirectory)
    }

    static func availableBytes(at folder: URL) -> Int64? {
        if folder == ModelDownloads.root && !FileManager.default.fileExists(atPath: folder.path) {
            return DownloadArtifact.availableBytes(at: URL.applicationSupportDirectory)
        }
        return DownloadArtifact.availableBytes(at: folder)
    }
}

enum ModelDiscovery {
    /// Inspect the selected folder, its direct children, and Hugging Face snapshot directories.
    /// Never recurse into weights, blobs, staging directories, or unrelated directory trees.
    static func scan(_ root: URL, excluding known: Set<URL> = []) -> [LocalModel] {
        let fm = FileManager.default
        func directories(_ folder: URL) -> [URL] {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            let urls = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                    options: [.skipsHiddenFiles])) ?? []
            return urls.filter {
                guard let values = try? $0.resourceValues(forKeys: Set(keys)) else { return false }
                return values.isDirectory == true && values.isSymbolicLink == false
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        func snapshots(_ repo: URL) -> [URL] {
            let folder = repo.appending(path: "snapshots", directoryHint: .isDirectory)
            guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return [] }
            return directories(folder)
        }
        var candidates = [root]
        if root.lastPathComponent.hasPrefix("models--") {
            candidates += snapshots(root)
        } else {
            let children = directories(root)
            candidates += children.filter { !$0.lastPathComponent.hasPrefix("models--") }
            var repositories = children.filter { $0.lastPathComponent.hasPrefix("models--") }
            if let hub = children.first(where: { $0.lastPathComponent == "hub" }) {
                repositories += directories(hub).filter { $0.lastPathComponent.hasPrefix("models--") }
            }
            for repository in repositories { candidates += snapshots(repository) }
        }
        return candidates.compactMap { folder in
            guard !known.contains(folder.resolvingSymlinksInPath()), fm.isReadableFile(atPath: folder.appending(path: "config.json").path) else { return nil }
            return try? LocalModel(file: folder)
        }
    }
}

/// An unavailable folder and an unmounted volume need different recovery instructions.
struct ModelVolumeSnapshot {
    private let volumes: [(path: String, uuid: String?)]?

    init() {
        let key = URLResourceKey.volumeUUIDStringKey
        volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [key], options: [])?.map { volume in
            (volume.standardizedFileURL.path, (try? volume.resourceValues(forKeys: [key]))?.volumeUUIDString)
        }
    }

    func isDisconnected(_ url: URL, volumeID: String?) -> Bool {
        guard let volumes, !volumes.isEmpty else { return false }
        let parts = url.standardizedFileURL.pathComponents
        let expectedMount = parts.count >= 3 && parts[1] == "Volumes" ? "/Volumes/" + parts[2] : nil
        if let volumeID {
            if volumes.contains(where: { $0.uuid == volumeID }) { return false }
            if let expectedMount, volumes.contains(where: { $0.path == expectedMount && $0.uuid == nil }) { return false }
            return true
        }
        guard let expectedMount else { return false }
        return !volumes.contains { $0.path == expectedMount }
    }
}

struct ModelDirectorySelection: Codable, Equatable, Sendable {
    var active: ModelDirectory? // nil uses the app’s default download location.
    var previous: [ModelDirectory]
}
