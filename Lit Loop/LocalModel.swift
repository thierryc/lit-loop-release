import Foundation

struct LocalModel: Codable, Identifiable, Equatable, Sendable {
    private(set) var id: UUID
    private(set) var file: URL
    let catalogID: String?
    private let ownsFiles: Bool?
    private let sharedFileSizes: [String: Int64]?

    var isSharedSnapshot: Bool {
        sharedFileSizes != nil || (!isManaged && catalogID != nil && file.deletingLastPathComponent().lastPathComponent == "snapshots")
    }

    // A cache prune can remove individual blobs while leaving the revision directory in place.
    private var hasSnapshotFiles: Bool {
        guard isSharedSnapshot else { return true }
        if let sizes = sharedFileSizes ?? CatalogModel.all.first(where: { $0.id == catalogID }).map({
            Dictionary(uniqueKeysWithValues: $0.files.map { ($0.name, $0.bytes) })
        }) {
            return sizes.allSatisfy { name, bytes in
                let url = file.appending(path: name).resolvingSymlinksInPath()
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                return values?.isRegularFile == true && values?.fileSize.map(Int64.init) == bytes
            }
        }
        // Older custom-link records predate stored manifests. Validate their MLX folder structure.
        return (try? LocalModel(file: file)) != nil
    }

    // Optional fields keep the original {id,file,catalogID} records decodable.
    private var recordedKind: MLXModelKind?
    private var bookmark: Data?
    private(set) var volumeID: String?
    private var fileNumber: UInt64?

    var kind: MLXModelKind { recordedKind ?? CatalogModel.all.first { $0.id == catalogID }?.kind ?? .text }
    var categories: Set<CatalogModel.Category> {
        if let entry = CatalogModel.all.first(where: { $0.id == catalogID }) { return entry.categories }
        switch kind {
        case .text: return [.text]
        case .vision: return [.vision]
        case .audio: return [.audio]
        case .embedding: return [.embedding]
        case .decision: return [.decision]
        }
    }
    var isManaged: Bool { isMLX && (ownsFiles ?? (catalogID != nil)) }
    var isAvailable: Bool {
        guard FileManager.default.isReadableFile(atPath: file.path) else { return false }
        return (volumeID == nil || (try? file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volumeID) &&
            (fileNumber == nil || ModelDirectory.fileNumber(file) == fileNumber) && hasSnapshotFiles
    }

    func keepingLibraryID(_ id: UUID) -> Self {
        var copy = self
        copy.id = id
        return copy
    }

    // The volume ID and inode survive directory renames, including mount-point renames.
    var referenceKey: String {
        if let volumeID, let fileNumber { return volumeID + "/" + String(fileNumber) }
        return file.resolvingSymlinksInPath().standardizedFileURL.path
    }

    mutating func refreshLocation() {
        if let bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutMounting, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale),
               volumeID == nil || (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volumeID,
               fileNumber == nil || ModelDirectory.fileNumber(url) == fileNumber {
                file = URL(filePath: url.path, directoryHint: isMLX ? .isDirectory : .notDirectory)
                if stale { self.bookmark = try? file.bookmarkData() }
            }
        } else if isMLX && isAvailable {
            recordLocation()
            recordedKind = try? MLXModelKind.detect(folder: file)
        }
    }

    private mutating func recordLocation() {
        bookmark = try? file.bookmarkData()
        volumeID = try? file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        fileNumber = ModelDirectory.fileNumber(file)
    }

    var isMLX: Bool { file.hasDirectoryPath }
    var name: String {
        guard isMLX else { return file.deletingPathExtension().lastPathComponent }
        if let catalogID, catalogID.hasPrefix("hf:"), let revision = catalogID.lastIndex(of: "@") {
            return String(catalogID[catalogID.index(catalogID.startIndex, offsetBy: 3)..<revision])
        }
        let parent = file.deletingLastPathComponent()
        if parent.lastPathComponent == "snapshots" {
            let repository = parent.deletingLastPathComponent().lastPathComponent
            if repository.hasPrefix("models--") {
                return repository.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/") +
                    " · " + file.lastPathComponent.prefix(7)
            }
        }
        return file.lastPathComponent
    }
    var recommendedForPicker: Bool { catalogID.map(CatalogModel.recommendedPickerIDs.contains) ?? false }

    var libraryName: String {
        switch catalogID {
        case "qwen3-8b-q4": "Qwen3-8B"
        case "qwen35-4b-q4": "Qwen3.5-4B"
        case "gpt-oss-20b": "gpt-oss-20b"
        case "qwen3-coder-30b-q4": "Qwen3-Coder-30B-A3B"
        default: CatalogModel.all.first { $0.id == catalogID }?.name ?? name
        }
    }
    var alias: String { "lit-loop-" + id.uuidString.lowercased() }

    var filesToReveal: [URL] {
        guard !isMLX, let suffix = file.lastPathComponent.range(of: #"-[0-9]{5}-of-[0-9]{5}\.gguf$"#,
                                                                options: [.regularExpression, .caseInsensitive]) else { return [file] }
        let name = file.lastPathComponent
        let prefix = String(name[..<suffix.lowerBound])
        let ending = String(name[suffix].dropFirst(6))
        let siblings = (try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        let shards = siblings.filter {
            let candidate = $0.lastPathComponent
            guard candidate.count == name.count, candidate.hasPrefix(prefix + "-"), candidate.hasSuffix(ending) else { return false }
            return candidate.dropFirst(prefix.count + 1).prefix(5).allSatisfy { $0.isASCII && $0.isNumber }
        }
        return shards.isEmpty ? [file] : shards.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    var llamaPreset: String? {
        let path = file.path(percentEncoded: false)
        guard !isMLX, path.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return "[lit-local-loop/\(id.uuidString.lowercased()):GGUF]\nmodel = " + path + "\n"
    }

    init(file: URL, catalogID: String? = nil, id: UUID = UUID(), ownsFiles: Bool = false, sharedFiles: [CatalogModel.File]? = nil) throws {
        self.sharedFileSizes = sharedFiles.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.name, $0.bytes) }) }
        self.ownsFiles = ownsFiles
        let file = file.standardizedFileURL
        if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let contents = try FileManager.default.contentsOfDirectory(atPath: file.path)
            func readableFile(_ name: String) -> Bool {
                let url = file.appending(path: name).resolvingSymlinksInPath()
                return FileManager.default.isReadableFile(atPath: url.path) &&
                    (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            guard readableFile("config.json"), readableFile("tokenizer.json"),
                  contents.contains(where: { $0.hasSuffix(".safetensors") && readableFile($0) }) else {
                throw LoopError("Choose an MLX folder containing config.json, tokenizer.json, and model weights.")
            }
            if contents.contains("model.safetensors.index.json") {
                let data = try Data(contentsOf: file.appending(path: "model.safetensors.index.json"))
                let index = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard let weights = index?["weight_map"] as? [String: String], !weights.isEmpty,
                      Set(weights.values).allSatisfy({ contents.contains($0) && $0.hasSuffix(".safetensors") && readableFile($0) }) else {
                    throw LoopError("One or more model weights are missing. Choose a complete MLX folder.")
                }
            }
            self.id = id
            self.file = URL(filePath: file.path, directoryHint: .isDirectory)
            self.catalogID = catalogID
            let kind = try MLXModelKind.detect(folder: file)
            if kind == .vision || kind == .audio {
                guard readableFile("preprocessor_config.json") else {
                    throw LoopError("This model folder is missing preprocessor_config.json.")
                }
            }
            self.recordedKind = kind
            recordLocation()
            return
        }
        guard file.pathExtension.lowercased() == "gguf" else {
            throw LoopError("Choose an MLX folder containing config.json, tokenizer.json, and model weights.")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 4) == Data("GGUF".utf8) else {
            throw LoopError("“\(file.lastPathComponent)” is not a readable GGUF model.")
        }
        if let shard = file.lastPathComponent.range(of: #"-\d{5}-of-\d{5}\.gguf$"#,
                                                     options: [.regularExpression, .caseInsensitive]),
           !file.lastPathComponent[shard].hasPrefix("-00001-") {
            throw LoopError("Choose the first shard of “\(file.lastPathComponent)”.")
        }
        self.id = id
        self.file = file
        self.catalogID = catalogID
    }
}

struct LoopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
